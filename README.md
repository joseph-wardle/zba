# zba

A Game Boy Advance emulation core in Zig, aiming to be an accurate, deterministic, and readable model of the hardware.

## Building

Requires Zig 0.17.1.

```sh
zig build test
zig fmt --check build.zig build.zig.zon src
```

The core is exposed as the Zig module `zba` and has no dependencies.

## License

Licensed under either of [Apache License, Version 2.0](LICENSE-APACHE) or [MIT license](LICENSE-MIT) at your option.

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in this work, as defined in the Apache-2.0 license, shall be dual licensed as above, without any additional terms or conditions.
