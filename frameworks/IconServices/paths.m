#include "path_methods.h"

static const path_method methods[] = {
    {"ISAssetCatalogResource", "assetCatalogResourceWithURL:imageName:error:", .paths = 1 << 0, .error = 2,
     .class_method = true},
};

__attribute__((constructor)) static void initialize(void) {
    route_path_methods(methods, sizeof(methods) / sizeof(*methods));
}
