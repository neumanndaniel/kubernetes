IMAGE   := neumanndaniel/gvisor
TAG     := latest
PLATFORMS := linux/amd64,linux/arm64

.PHONY: build push build-local

## Build and load one platform locally (default: builder's native platform).
## Example: make build PLATFORM=linux/amd64 TAG=amd64
build:
	docker buildx build $(if $(PLATFORM),--platform $(PLATFORM)) \
		--tag $(IMAGE):$(TAG) \
		--load \
		.

## Build and push a multi-platform image to the registry
push:
	docker buildx build \
		--platform $(PLATFORMS) \
		--tag $(IMAGE):$(TAG) \
		--push \
		.

## Build for the local machine's architecture only (fast, no emulation)
build-local:
	docker build --tag $(IMAGE):$(TAG) .
