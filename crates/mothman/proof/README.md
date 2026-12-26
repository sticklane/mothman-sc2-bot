# Rattle contracts

Pass a dedicated external work directory and reuse the same dedicated external
cache across proof runs.

```sh
python3 -B crates/mothman/proof/rattle.py "$rattle_checkout" "$proof_work" --cache "$proof_cache"
```

The work directory keeps the generated module and extracts the current Rust
bodies on every run. Bazel uses one output base under the cache, even when
successive runs use different work directories. Concurrent runs sharing the
cache or work parent wait for one another. The default cache is
`~/sc2-local-arena/rattle-cache`. Existing Bazel output directories are preserved.

Run the Python tests without invoking Bazel.

```sh
python3 -B -m unittest discover -s crates/mothman/proof -p test_rattle.py
```
