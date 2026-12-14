# Local evaluation

From a normal host terminal under the arena account, run

    cd ~/sc2-local-arena/eval-loop
    ./start-host.sh
    python3 -B scheduler.py status

The script checks Podman, the cached image and systemd before handing off. It waits for the running scheduler to drain and starts a user service enabled at login. Open runtime/index.html for the monitor. If work must continue after logout, enable lingering with loginctl enable-linger for the arena account. Sleep suspends work.

For a foreground session use python3 -B scheduler.py run. The exclusive lock disallows duplicate schedulers. Use scheduler.py pause and resume to control admission. Stop the user service with systemctl --user stop mothman-local-eval.service. Use scheduler.py stop to drain a foreground instance. Check runtime/status.json, runtime/events.jsonl and the attempt's worker.log before treating a result as current.

The scheduler checks source every minute. Keep runtime/base-ec090125, the pinned control archive plus the host's portable Racket runtime and configuration. Native daemon helpers copy, prune, compile and check container availability. Exact scenario IDs and paired manifests use the underlying snapshot runners directly because the legacy tier queue cannot accept them. The old daemon stays paused. Nothing deploys or requests rated games.

One CPU pair runs at a time. Macro and histogram refresh per revision and hourly. Each arm gets 900 seconds. Failed jobs back off from one minute to an hour. Blocks stay pinned until both arms finish. Partial attempts retain evidence and retry both arms. New work stops below 40 GiB free. Archive old runs before this reserve is reached.

SC2 checks the local arena image and existing SC2 containers every two minutes while waiting. One paired SC2 job can run at a time. Each revision gets a screen and targeted drills. Other jobs rotate through tactical, external, attack and defense panels. Only a complete, positive screen opens reserved confirmation. Check individual comparisons for invalid matches and behavior failures. Local ladder reports include media jobs. GPU rendering and Sites publication remain separate. The 900 questions are coverage targets. They do not establish execution of every strategy.
