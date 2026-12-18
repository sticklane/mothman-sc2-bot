"""Offline diagnostic. Predict additional worker damage from current tracker evidence."""

import json
from collections import Counter, defaultdict
from math import log1p

from play_review import encode, save
from situations import SCOUTS, WINDOW

THREATS = (
    "Zergling",
    "Roach",
    "Baneling",
    "Mutalisk",
    "Marine",
    "Reaper",
    "Hellion",
    "Marauder",
    "Stalker",
    "Zealot",
    "Oracle",
    "Adept",
    "DarkTemplar",
    "Unknown",
)
FEATURES = [
    "age",
    "main",
    "workers_hit",
    "sampled_attackers",
    "static",
    "front_ready",
    "front_pending",
    "own_types",
    "enemy_types",
    "scout",
    *("us_" + r for r in "PTZ"),
    *("them_" + r for r in "PTZ"),
    *THREATS,
    "log_own_sample",
    "log_enemy_sample",
    "log_threat_sample",
    "other_home",
    "other_raid",
    "other_field",
]


def features(match, tick, c):
    ready = sum(b[3] for b in c["front"])
    own, enemy = c.get("sample", ({}, {}))
    return [
        min(1, tick / (20 * WINDOW)),
        c["site"] == "main",
        min(3, c["hit"]) / 3,
        min(8, c["tags"]) / 8,
        min(4, len(c["static"])) / 4,
        min(5, ready) / 5,
        min(5, len(c["front"]) - ready) / 5,
        min(6, len(c["ours"])) / 6,
        min(6, len(c["theirs"])) / 6,
        c["threat"] in SCOUTS,
        *(match[i] == r for i in (0, 2) for r in "PTZ"),
        *(c["threat"] == n for n in THREATS),
        log1p(sum(own.values())),
        log1p(sum(enemy.values())),
        log1p(enemy.get(c["threat"], 0)),
        *(min(4, n) / 4 for n in c["parallel"]),
    ]


ARENA_BUILD = 75689  # 4.10.0, verified from AI Arena and local evaluation replays


def examples(db):
    rows = db.execute(
        """select sha,side,seq,source,split,matchup,tick,context,outcome,threat
          from cases join sides using(sha,side) join games using(sha) join game_builds using(sha)
          where role='defend' and json_extract(context,'$.site')!='fallen base' and complete and split in ('train','validation')
          and baseBuild=? and (source='pro' and year>=2025 or (bot and not exists
            (select 1 from sides s where s.sha=games.sha and s.side!=sides.side and s.bot)))
          order by sha,side,seq""",
        (ARENA_BUILD,),
    )
    for sha, side, seq, domain, split, match, t, ctx, target, threat in rows:
        yield (
            split,
            domain,
            (match, threat),
            (sha, side, seq),
            features(match, t, json.loads(ctx)),
            int(json.loads(target)["worker"][0] > 0),
        )


def exposure_key(group, values):
    # Keep every forecast input except exact age within the opening or later play.
    # Age reaches 1 at ten minutes. Group retains the actual threat name.
    return group, values[0] < 4 / 10, tuple(values[1:])


def learning_curve(training, held, targets, first, final):
    """Score the same held-out windows twice, counting each training replay once."""
    groups = defaultdict(list)
    for (domain, replay, context), y, a, b in zip(
        held, targets, first, final, strict=True
    ):
        n = len(training.get(context, ()))
        groups[domain, min(n, 2)].append((replay, (a - y) ** 2, (b - y) ** 2))
    return [
        {
            "source": domain,
            "games_seen": ("0", "1", "2+")[bucket],
            "games": len({r[0] for r in rows}),
            "windows": len(rows),
            "first": round(sum(r[1] for r in rows) / len(rows), 5),
            "final": round(sum(r[2] for r in rows) / len(rows), 5),
        }
        for (domain, bucket), rows in sorted(groups.items())
    ]


def fit(x, y, valid, *, checkpoint=False, seed=1700):
    import torch
    from torch import nn

    torch.manual_seed(seed)
    net = nn.Sequential(nn.Linear(x.size(1), 16), nn.Tanh(), nn.Linear(16, 1))
    optimizer = torch.optim.AdamW(net.parameters(), lr=0.01)
    first = None
    for epoch in range(8):
        for idx in torch.randperm(len(y)).split(1024):
            loss = nn.functional.binary_cross_entropy_with_logits(
                net(x[idx]).flatten(), y[idx]
            )
            optimizer.zero_grad()
            loss.backward()
            optimizer.step()
        if checkpoint and epoch == 0:
            with torch.no_grad():
                first = net(valid).flatten().sigmoid()
    with torch.no_grad():
        weights = {k: v.tolist() for k, v in net.state_dict().items()}
        pred = net(valid).flatten().sigmoid()
        if checkpoint:
            return pred, weights, first
        return pred, weights


def predict(weights, match, tick, context, *, local=False):
    """JSON inference for a single offline review. No live policy dependencies."""
    x = features(match, tick, context)
    # Previous exports had the same prefix followed directly by concurrency.
    if len(weights["0.weight"][0]) == len(x) - 3:
        del x[-6:-3]
    if local:
        x[-3:] = [0, 0, 0]
    return predict_values(weights, x)


def predict_values(weights, x):
    from math import exp, tanh

    hidden = [
        tanh(sum(w * v for w, v in zip(row, x, strict=True)) + b)
        for row, b in zip(weights["0.weight"], weights["0.bias"], strict=True)
    ]
    z = (
        sum(a * b for a, b in zip(hidden, weights["2.weight"][0], strict=True))
        + weights["2.bias"][0]
    )
    return 1 / (1 + exp(-z))


def train(db, folder):
    import torch

    torch.set_num_threads(1)
    x, y, v, target, keys = [], [], [], [], []
    counts, hits, domains = Counter(), Counter(), Counter()
    training = defaultdict(set)
    held = []
    for split, domain, group, key, values, label in examples(db):
        context = exposure_key(group, values)
        if split == "train":
            training[context].add(key[0])
            counts[group] += 1
            hits[group] += label
            domains[domain] += 1
            x.append(values)
            y.append(label)
        else:
            held.append((domain, key[0], context))
            keys.append((domain, key, group))
            v.append(values)
            target.append(label)
    if not v or not x or len(set(y)) < 2:
        save(folder / "risk.json", encode({}))
        return {}
    x, y, v, target = (torch.tensor(a, dtype=torch.float32) for a in (x, y, v, target))
    pred, weights, first = fit(x, y, v, checkpoint=True)
    curve = learning_curve(
        training, held, target.tolist(), first.tolist(), pred.tolist()
    )
    # Control for initialization and minibatch order in the ablation.
    local_x, local_v = x.clone(), v.clone()
    local_x[:, -3:] = 0
    local_v[:, -3:] = 0
    alone, local_weights = fit(local_x, y, local_v)
    # Keep concurrency and network shape fixed to isolate the position samples.
    masked_x, masked_v = x.clone(), v.clone()
    masked_x[:, -6:-3] = 0
    masked_v[:, -6:-3] = 0
    masked, _ = fit(masked_x, y, masked_v)
    prior = float(y.mean())
    baseline = torch.tensor(
        [(hits[g] + 10 * prior) / (counts[g] + 10) for _, _, g in keys]
    )
    report = {
        "training": domains,
        "validation": {},
        "baseBuild": ARENA_BUILD,
        "curve": curve,
    }
    for domain in sorted({d for d, _, _ in keys}):
        mask = torch.tensor([d == domain for d, _, _ in keys])
        metrics = {
            k: round(float(((est[mask] - target[mask]) ** 2).mean()), 5)
            for k, est in (
                ("baseline", baseline),
                ("local", alone),
                ("parallel", pred),
                ("no_sample", masked),
            )
        }
        metrics.update(
            n=int(mask.sum()),
            games=len({k[0] for d, k, _ in keys if d == domain}),
            losses=int(target[mask].sum()),
        )
        report["validation"][domain] = metrics
    save(
        folder / "risk.json",
        encode(
            {
                "features": FEATURES,
                "weights": weights,
                "local_weights": local_weights,
                "report": report,
            }
        ),
    )
    report["scores"] = {
        ":".join(map(str, key)): [round(a, 4), round(b, 4)]
        for (_, key, _), a, b in zip(keys, alone.tolist(), pred.tolist(), strict=True)
    }
    return report
