.PHONY: all clean fmt lint

all:
	go run ./cmd/build

clean:
	rm -rf build

fmt:
	golangci-lint fmt
	git ls-files '*.[chm]' | xargs xcrun clang-format -i

lint:
	golangci-lint run ./...
