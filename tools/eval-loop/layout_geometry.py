"""Potential wall geometry from observed, coexisting building footprints."""

from itertools import combinations

from wall_drills import BASE, CUTOFF, lanes, touches


def footprint(point, width):
    x, y = (round(coord - width / 2) for coord in point)
    return {(x + dx, y + dy) for dx in range(width) for dy in range(width)}


def home_geometry(side, widths, through=CUTOFF):
    """Summarize completed home-half sites, treating lowered Depots as raised.

    Site lifetimes are half-open. The decoder ends a site at lift or uproot
    because landing coordinates are unavailable. This measures potential
    geometry only, without terrain, passage, or player intent.
    """
    end = side["end"]
    cutoff = min(through, end)
    pieces = []
    for site in side["locations"]:
        kind, done = site["kind"], site["completed"]
        if (
            kind in BASE
            or kind not in widths
            or site["forward_proxy"]
            or done is None
            or done > cutoff
        ):
            continue
        until = site["until"] if site["until"] is not None else end
        if done < until:
            center = tuple(site["point"])
            pieces.append((kind, center, done, until, footprint(center, widths[kind])))

    def standing(tick):
        return [
            (kind, pad) for kind, _, done, until, pad in pieces if done <= tick < until
        ]

    contacts = {}
    chain = gap = None
    # Completions can introduce contacts. Departures can uncover a gap.
    boundaries = sorted(
        {t for _, _, done, until, _ in pieces for t in (done, until) if t <= cutoff}
    )
    for tick in boundaries:
        sites = standing(tick)
        if len(sites) < 2:
            continue
        kinds, pads = zip(*sites)
        neighbors = [0] * len(pads)
        for i, j in combinations(range(len(pads)), 2):
            if touches(pads[i], pads[j]):
                key = " + ".join(sorted((kinds[i], kinds[j])))
                contacts.setdefault(key, tick)
                neighbors[i] += 1
                neighbors[j] += 1
        chain = bool(chain or any(n >= 2 for n in neighbors))
        gap = bool(gap or next(lanes(set().union(*pads), 1), None))

    first_lowers = {
        (tuple(depot["point"]), depot["done"]): min(
            (t for t, down in depot["switches"] if down), default=None
        )
        for depot in side["depots"]
    }
    lower_adjacent = None
    for kind, center, done, until, pad in pieces:
        if kind != "SupplyDepot":
            continue
        lower = first_lowers.get((center, done))
        lower_adjacent = bool(
            lower_adjacent
            or (
                lower is not None
                and done <= lower < until
                and lower <= cutoff
                and any(
                    other is not pad and touches(pad, other)
                    for _, other in standing(lower)
                )
            )
        )
        if lower_adjacent:
            break

    return {
        "touching_pair": bool(contacts) if chain is not None else None,
        "contacts": contacts if chain is not None else None,
        "chain": chain,
        "one_tile_gap": gap,
        "first_lower_adjacent": lower_adjacent,
    }
