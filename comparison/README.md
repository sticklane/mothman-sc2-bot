# Refresh the Racket comparison group

The eight Racket entries use a single tested build. The four standard Rust entries and four Rust rush entries keep their existing packages. This manual experiment does not certify an automatic promotion.

1. Record the active identities, archives, upload times and game counts for all 16 entries. Retain the last verified Racket archives for rollback.
2. In an isolated checkout of the chosen main commit, run the same full Racket suite and focused release tests as `tools/eval-loop/run-release.sh`. Use the first 12 hex digits of the tested commit for `MOTHMAN_BUILD_VERSION` and set `PLT_CS_COMPILE_LIMIT=1000000`. Run `racket ladder/build-aiarena-zip.rkt --all-races` followed by `python3 -B tools/eval-loop/arena_release.py smoke "$RUN" "$MOTHMAN_BUILD_VERSION"`.
3. Stage the four tested ZIPs under `comparison/ladder/`. Leave the normal automatic publisher's four root ZIPs and evidence intact. Check the diff before pushing. A push of the comparison directory alone does not deploy.
4. Once the comparison release is on main, dispatch the workflow with the tested stamp. A different stamp or a partial Racket group fails selection.

```sh
gh workflow run deploy-aiarena.yml --ref main \
  -f bots="comparison-$MOTHMAN_BUILD_VERSION" \
  -f request_matches=0 -f activate_competition=false
```

5. Verify all eight remote digests against the repacked builds. Refresh all 16 with the replay metadata workflow and `tools/eval-loop/native_standings.py`. Confirm every Rust digest and update timestamp stayed fixed. Under the publisher lock, archive the prior reference and trial. Use the verified build snapshot and all new upload times as the comparison baseline. Keep prior paired records separate. For a rollback, restage the saved Racket packages and dispatch their original stamp.

For a fair comparison, use games that start after both members of a comparison were updated. Group by race, resolved Random matchup and opening. Existing Arena ratings and lifetime game counts follow the slot across uploads.
