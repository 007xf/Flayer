# Tests

Unit tests use the Swift Testing framework (`import Testing`) and live in
`Tests/FlayerTests`.

Run them with:

```bash
make test
```

`make test` runs one test at a time and is the run that counts. `make test-parallel` runs the same tests in parallel:
it is quicker, but time bounds then include the wait for the shared main actor, so it is informational only
(`docs/BUILD.md`).

Plain `swift test` fails on a Command Line Tools-only installation because
`Testing.framework` is not on the default framework search path; the Makefile adds
`-F/Library/Developer/CommandLineTools/Library/Developer/Frameworks` (and the
matching runtime rpath). On a full Xcode toolchain, `swift test` works directly.

The media layer additionally ships dependency-free runtime self-tests
(`MediaSelfTests.runAll()`, reachable via `Flayer --self-test`) which
compile all 34 Metal shader ports, verify shader resources and exercise the Core
Image video pipeline and audio processor.
