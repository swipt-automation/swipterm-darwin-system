// Apple's operators new and delete with a type descriptor, which clang calls under -ftyped-cxx-new-delete: macOS's
// forward them to the operators without one.
#include <cstddef>
#include <new>

namespace std {
enum class __type_descriptor_t : unsigned long long;
}

#define EXPORT [[gnu::visibility("default")]]

using std::align_val_t;
using std::nothrow_t;
using std::size_t;
using descriptor = std::__type_descriptor_t;

EXPORT void *operator new(size_t size, descriptor) { return ::operator new(size); }
EXPORT void *operator new[](size_t size, descriptor) { return ::operator new[](size); }
EXPORT void *operator new(size_t size, descriptor, const nothrow_t &tag) noexcept {
    return ::operator new(size, tag);
}
EXPORT void *operator new[](size_t size, descriptor, const nothrow_t &tag) noexcept {
    return ::operator new[](size, tag);
}
EXPORT void *operator new(size_t size, descriptor, align_val_t alignment) {
    return ::operator new(size, alignment);
}
EXPORT void *operator new[](size_t size, descriptor, align_val_t alignment) {
    return ::operator new[](size, alignment);
}
EXPORT void *operator new(size_t size, descriptor, align_val_t alignment, const nothrow_t &tag) noexcept {
    return ::operator new(size, alignment, tag);
}
EXPORT void *operator new[](size_t size, descriptor, align_val_t alignment, const nothrow_t &tag) noexcept {
    return ::operator new[](size, alignment, tag);
}

EXPORT void operator delete(void *pointer, descriptor) noexcept { ::operator delete(pointer); }
EXPORT void operator delete[](void *pointer, descriptor) noexcept { ::operator delete[](pointer); }
EXPORT void operator delete(void *pointer, descriptor, const nothrow_t &tag) noexcept {
    ::operator delete(pointer, tag);
}
EXPORT void operator delete[](void *pointer, descriptor, const nothrow_t &tag) noexcept {
    ::operator delete[](pointer, tag);
}
EXPORT void operator delete(void *pointer, descriptor, size_t size) noexcept { ::operator delete(pointer, size); }
EXPORT void operator delete[](void *pointer, descriptor, size_t size) noexcept { ::operator delete[](pointer, size); }
EXPORT void operator delete(void *pointer, descriptor, align_val_t alignment) noexcept {
    ::operator delete(pointer, alignment);
}
EXPORT void operator delete[](void *pointer, descriptor, align_val_t alignment) noexcept {
    ::operator delete[](pointer, alignment);
}
EXPORT void operator delete(void *pointer, descriptor, align_val_t alignment, const nothrow_t &tag) noexcept {
    ::operator delete(pointer, alignment, tag);
}
EXPORT void operator delete[](void *pointer, descriptor, align_val_t alignment, const nothrow_t &tag) noexcept {
    ::operator delete[](pointer, alignment, tag);
}
EXPORT void operator delete(void *pointer, descriptor, size_t size, align_val_t alignment) noexcept {
    ::operator delete(pointer, size, alignment);
}
EXPORT void operator delete[](void *pointer, descriptor, size_t size, align_val_t alignment) noexcept {
    ::operator delete[](pointer, size, alignment);
}
