#!/bin/bash

set -o errexit
set -o nounset
set -o pipefail

LAMBDA_NAME="$1"
REGISTRY="$2"
IMAGE_NAME="$3"
DEPLOY_TAG="$4"
PUBLISH="${PUBLISH:-false}"
ENV_TAG="${ENV_TAG:-}"

IMAGE_URI="${REGISTRY}/${IMAGE_NAME}:${DEPLOY_TAG}"

publish_args=()
if [[ "$PUBLISH" == "true" ]]; then
  publish_args+=(--publish)
fi

echo "Identifying function: ${LAMBDA_NAME}" 
FUNCTION_ARN=$(aws lambda get-function-configuration \
  --function-name "${LAMBDA_NAME}" \
  --query 'FunctionArn' \
  --output text)

echo "Updating function ${FUNCTION_ARN} to image ${IMAGE_URI}"
# The [@]+ guard makes an empty publish_args expand to no argument at all,
# rather than tripping `nounset` on bash 3.2.
REVISION_ID=$(aws lambda update-function-code \
  --function-name "${LAMBDA_NAME}" \
  --image-uri "${IMAGE_URI}" \
  ${publish_args[@]+"${publish_args[@]}"} \
  --query 'RevisionId' \
  --output text)

echo "Revision id: ${REVISION_ID}"

echo "Awaiting function update" 
aws lambda wait function-updated --function-name "${LAMBDA_NAME}"

if [[ -n "$ENV_TAG" ]]; then
  # The registry is ACCOUNT.dkr.ecr.REGION.amazonaws.com with an optional
  # namespace, which is part of the repository's name.
  REGISTRY_ID="${REGISTRY%%.*}"
  REPOSITORY="${IMAGE_NAME}"
  if [[ "$REGISTRY" == */* ]]; then
    REPOSITORY="${REGISTRY#*/}/${IMAGE_NAME}"
  fi

  # The digest the function resolved, not the deploy tag looked up again,
  # which could have been pushed over since the update.
  DIGEST="sha256:$(aws lambda get-function-configuration \
    --function-name "${LAMBDA_NAME}" \
    --query 'CodeSha256' \
    --output text)"

  echo "Moving tag ${ENV_TAG} to ${REPOSITORY}@${DIGEST}"
  IMAGE=$(aws ecr batch-get-image \
    --registry-id "${REGISTRY_ID}" \
    --repository-name "${REPOSITORY}" \
    --image-ids imageDigest="${DIGEST}" \
    --query 'images[0]' \
    --output json)
  if [[ "$(jq -r '.imageId.imageDigest // empty' <<<"${IMAGE}")" != "${DIGEST}" ]]; then
    echo "No image ${DIGEST} in ${REPOSITORY}, so ${ENV_TAG} was not moved" >&2
    exit 1
  fi

  # Written to a file byte for byte and put with its digest, so the tag can
  # only land on that image.
  MANIFEST_FILE=$(mktemp)
  trap 'rm -f "${MANIFEST_FILE}"' EXIT
  jq -j '.imageManifest' <<<"${IMAGE}" >"${MANIFEST_FILE}"
  MEDIA_TYPE=$(jq -r '.imageManifestMediaType' <<<"${IMAGE}")

  # ECR refuses to put a tag on the image that already has it, which happens
  # when the same image is deployed again.
  if ! PUT_ERROR=$(aws ecr put-image \
    --registry-id "${REGISTRY_ID}" \
    --repository-name "${REPOSITORY}" \
    --image-tag "${ENV_TAG}" \
    --image-manifest "file://${MANIFEST_FILE}" \
    --image-manifest-media-type "${MEDIA_TYPE}" \
    --image-digest "${DIGEST}" \
    --query 'image.imageId.imageDigest' \
    --output text 2>&1); then
    if [[ "$PUT_ERROR" != *ImageAlreadyExistsException* ]]; then
      echo "$PUT_ERROR" >&2
      exit 1
    fi
    echo "${ENV_TAG} is already on this image"
  fi
fi

echo "Done"
