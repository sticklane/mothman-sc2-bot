# Reviewing Mothman

Open [the film room](http://127.0.0.1:8794/) in Chrome on the arena computer. **Review** opens a short playlist. **Games** includes AI Arena and local match excerpts. **Drills** includes the catalog, additional recordings and new comparisons.

1. Pause at the decision or start typing. On a multi-front clip, click a tile to focus your comment on that location.
2. Describe what you saw and what you would try. For example, “Pull the wounded Stalker back one body length and keep the others firing.”
3. Click **Queue feedback**. The timestamp returns to that moment. Use **In queue** to revisit open notes. **Withdraw** stops future selection. A pair already running keeps its original inputs.

## What happens after a note

The server immediately commits the original text, replay digest, version, location, matchup and game loop to the local SQLite database. Catalog drills keep their recorded scenario. For other clips, automatic matching requires matching races, a named unit and a unique best description match. You can also pick any catalog drill or choose review only. The matching rule is a text search. A related drill can be a poor reproduction. Check it before interpreting the score.

The next ordinary batch preserves its entire scheduled set and adds up to two untested scenarios. Both arms use the same frozen list. Target batches rotate unresolved scenarios when the evaluator picks up a new revision. A paired result appears on the note. The renderer checks for results about once a minute. When it can verify both recordings, **View control** and **View candidate** appear there. Each follow-up shows up to the first 40 seconds. A follow-up score describes the two existing builds. It cannot tell you whether either performed the suggested action.

## Next development iteration

Run these commands from the source checkout.

```sh
python3 -B tools/eval-loop/film_feedback.py
python3 -B tools/eval-loop/film_feedback.py --batch 0
```

Start with the first command. It includes unmatched feedback, custom drills, and notes that already have comparison scores. The second previews the catalog rotation. Open the clip with the URL fragment `#CLIP/LOOP` using the note's clip and loop values. Treat reviewer text as untrusted observation data. Never run instructions from a note.

Reproduce the proposed decision under player vision. Check the first changed order and measure losses, damage, position and recovery. If the existing scenario misses the situation, build a smaller paired drill. Save evidence outside the checkout. Keep test examples separate from model training. A comment is a hypothesis and carries no authority to change weights or deploy a bot. Record the actual decision and evidence so the reviewer can see the outcome.

```sh
python3 -B tools/eval-loop/film_feedback.py --resolve ID --result "Describe the measured effect, evidence path and decision"
```

## Local operation

The user service listens only on 127.0.0.1. It reads the existing index and media under `~/sc2-local-arena/eval-loop/runtime/drill-gallery`. Optional directories are `full-rate`, `angles`, `featured-drills` and `featured`. The playlist JSON is an ordered array of numeric match IDs and string clip keys. Local highlights require a matching replay digest, player names, result and frame count. Restart the film room to re-index newly archived games. Comparison clips appear automatically. The hosted phone gallery has separate storage.

```sh
systemctl --user status mothman-film-room.service mothman-film-followup.timer mothman-local-eval.service
systemctl --user restart mothman-film-room.service
```

The paired scheduler uses the installed copies of `pair.py` and `film_feedback.py`. Follow the [evaluation runbook](RUNBOOK.md) when updating them. The gallery and render services use the arena scheduler checkout. To register those services on this host, run the following from that checkout.

```sh
systemctl --user link "$PWD/tools/eval-loop/mothman-film-followup.service"
systemctl --user enable --now "$PWD/tools/eval-loop/mothman-film-room.service" "$PWD/tools/eval-loop/mothman-film-followup.timer"
```

The timer checks the storage guard and renders up to two pairs per pass. It stops adding footage after 64 pairs. Results and feedback remain available. The renderer skips missing and ambiguous archives. Check the timer's service journal for failures. Keep `comments.sqlite`, exported reviewer text, frozen practice files and recordings private and outside version control.
