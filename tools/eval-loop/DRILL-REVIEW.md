# Review tactical drills

Run from the repository root on the arena host. The renderer needs the local
SC2 installation, matching maps, replay libraries, and graphics access.
Keep the index, replays, renders, and notes outside the repository. The local
index contains absolute paths.

```sh
export PYTHONPATH="$HOME/sc2-local-arena/pylibs:tools/eval-loop:tools"
python3 -B tools/eval-loop/drill_gallery.py index
python3 -B tools/eval-loop/drill_gallery.py render --jobs 4
python3 -B tools/eval-loop/drill_gallery.py serve
```

Open http://127.0.0.1:8794 on the arena host. Pause or scrub to a decision,
then add a comment. Tap its timestamp to revisit the frame. Export comments
before replacing any archived runs. The private phone site and this local
server have separate comment stores. These commands make no uploads.

The default output lives in ~/sc2-local-arena/eval-loop/runtime/drill-gallery.
Use the same `--root` for all three commands to keep a review snapshot.
Indexing picks one run per ID across the catalog, check batches and standalone
duels. Check the reported missing IDs and any render errors. Repeating render
resumes completed clips by key. A replay or time window change gives a new
key so earlier comments stay with the original clip. Restart serve after
reindexing.

Each drill records one frame per replay loop, or 22.4 frames per second at
normal playback. The frame buttons now advance one loop. The first 24 setup
loops may be absent. Rerunning render upgrades older sparse recordings
under their existing IDs, preserving comment timestamps. The phone player
accepts 24 MB per upload. Long clips use smaller frames to keep the full
frame rate. To stage an upgrade separately, copy the frozen index.json to
another directory and use that directory as the render root.

For concurrent drills the camera prioritizes an active losing fight
and then duration. Other fronts may be outside the frame. Use the local replay
for alternate angles. Results come from different builds and opponents.
Measure a gameplay change separately with paired runs.

## Compare movement between attacks

```sh
runtime="$HOME/sc2-local-arena/eval-loop/runtime"
python3 -B tools/eval-loop/volley_timing.py "$runtime/play" "$runtime/volley.jsonl" --workers 4
```

The tool joins players.json to archive.sqlite and checks each replay digest.
Review skipped protocols and missing files on stderr. The JSON lines retain
individual sequences, including unit forms outside the ranged summary.
The console groups movement-to-attack intervals by year and build.

These are inferred commands near an enemy kill attributed to a selected unit.
The sample favors successful fights. It cannot establish when a weapon fired,
how far a unit moved, or how often players kite. Compare explicit enemy targets
separately and inspect local weapon cooldowns in drills before changing micro.
A pooled interval is unsuitable as a fixed delay across units.
