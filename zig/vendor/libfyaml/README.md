This is the parser core from [libfyaml v1.0.0-rc2](https://github.com/pantoniou/libfyaml/releases/download/v1.0.0-rc2/libfyaml-1.0.0-rc2.tar.gz). The archive SHA-256 is `8a88775eef05eaeea865f80b4a2fd5703bfa87ae46a3cc4654fe7095c5a1f6b3`, verified against the [upstream release](https://github.com/pantoniou/libfyaml/releases/tag/v1.0.0-rc2).

The files come from include, src/lib, src/util and src/xxhash. The only upstream change is in src/util/fy-utils.c. When Darwin headers lack mach/mach_vm.h, fixed no-replace mappings fail with ENOTSUP. The parser core never requests these mappings. Generic values and reflection are disabled. The local skill_events.c bridge exposes scalar and anchor views valid until the event is freed. The Zig reader copies retained values.

Include the [MIT notice](LICENSE) and [xxHash BSD 2-Clause notice](src/xxhash/xxhash.c) in binary distributions.
