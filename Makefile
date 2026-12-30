.PHONY: all pack cmake resolve_release release_build release_upload release clean fmt lint

CMAKE_VERSION := 4.5.2
CMAKE_DIR := build/cmake-$(CMAKE_VERSION)
CMAKE_BIN := $(CMAKE_DIR)/CMake.app/Contents/bin

all:
	go run ./cmd/build

pack:
	go run ./cmd/build -pack

cmake: $(CMAKE_BIN)/cmake

resolve_release:
	@go run ./internal/cmd/release resolve "$$VERSION"

release_build:
	PATH="$(CURDIR)/$(CMAKE_BIN):$$PATH" bash internal/cmd/release/publish.sh release_build

release_upload:
	bash internal/cmd/release/publish.sh release_upload

release: release_build
	$(MAKE) --no-print-directory release_upload

$(CMAKE_BIN)/cmake:
	mkdir -p $(CMAKE_DIR)
	curl -fsSL --retry 3 https://github.com/Kitware/CMake/releases/download/v$(CMAKE_VERSION)/cmake-$(CMAKE_VERSION)-macos-universal.tar.gz -o $(CMAKE_DIR).tar.gz
	echo '55d0cc30ab949dfa074a84cce5b90b45554ed035e032cd6470bc8dae09e86778  $(CMAKE_DIR).tar.gz' | shasum -a 256 -c -
	tar -xzf $(CMAKE_DIR).tar.gz -C $(CMAKE_DIR) --strip-components=1

clean:
	rm -rf build Frameworks/LibSwiptermDarwinSystem.xcframework

fmt:
	golangci-lint fmt
	git ls-files '*.[chm]' | xargs xcrun clang-format -i

lint:
	golangci-lint run ./...
