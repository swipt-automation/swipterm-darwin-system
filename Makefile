.PHONY: all release upload clean fmt lint

CMAKE_VERSION := 4.5.2
CMAKE_DIR := build/cmake-$(CMAKE_VERSION)
CMAKE_BIN := $(CMAKE_DIR)/CMake.app/Contents/bin

all:
	go run ./cmd/build

release: $(CMAKE_BIN)/cmake
	PATH="$(CURDIR)/$(CMAKE_BIN):$$PATH" $(MAKE) all
	$(MAKE) upload

upload:
	bash tools/release.sh

$(CMAKE_BIN)/cmake:
	mkdir -p $(CMAKE_DIR)
	curl -fsSL --retry 3 https://github.com/Kitware/CMake/releases/download/v$(CMAKE_VERSION)/cmake-$(CMAKE_VERSION)-macos-universal.tar.gz -o $(CMAKE_DIR).tar.gz
	echo '55d0cc30ab949dfa074a84cce5b90b45554ed035e032cd6470bc8dae09e86778  $(CMAKE_DIR).tar.gz' | shasum -a 256 -c -
	tar -xzf $(CMAKE_DIR).tar.gz -C $(CMAKE_DIR) --strip-components=1

clean:
	rm -rf build

fmt:
	golangci-lint fmt
	git ls-files '*.[chm]' | xargs xcrun clang-format -i

lint:
	golangci-lint run ./...
