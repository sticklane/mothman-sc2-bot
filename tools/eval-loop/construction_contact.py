"""Compare a build command with site occupancy and the actual foundation."""

# Ability, structure and worker from the SC2 game data. All three sites are 3x3.
FIRST_PRODUCTION = {
    "Terran": (321, 21, 45),
    "Protoss": (883, 62, 84),
    "Zerg": (1155, 89, 104),
}


SUPPLY = {"Terran": (319, 19, 45), "Protoss": (881, 60, 84)}


def construction(samples, race, errors, *, supply=False):
    ability, structure, worker = (SUPPLY if supply else FIRST_PRODUCTION)[race]
    half_width = 1 if supply else 1.5
    allowed = {f"Some({ability})/Some(ActionResult({code}))" for code in (44, 208)}
    if set(errors) - allowed:
        raise ValueError(f"unexpected delayed errors {errors}")
    orders = []
    started = None
    for f in samples:
        units = f.get("units", ())
        tick = f["tick"]
        if started is None and orders:
            site = orders[-1]
            x, y = site["point"]
            for tag, enemy, kind, ux, uy, *_ in units:
                offset = max(abs(ux - x), abs(uy - y))
                if not enemy and kind == structure and offset <= 0.5:
                    started = tick
                    site["foundation"] = tag
                    break
                if enemy and offset <= half_width:
                    site.setdefault("first_enemy_center", tick)
        if started is not None:
            continue
        for cmd in f["commands"]:
            if cmd["source"] != 1 or cmd["ability"] != ability or cmd["code"] != 1:
                continue
            if len(cmd["tags"]) != 1 or not any(
                u[0] == cmd["tags"][0] and not u[1] and u[2] == worker for u in units
            ):
                raise ValueError("missing construction worker")
            orders.append(
                {"tick": tick, "point": cmd["point"], "builder": cmd["tags"][0]}
            )
    if not orders:
        raise ValueError("no accepted construction command")
    # A replacement on the same tile is a different commitment.
    present = None
    if started is not None:
        present = any(
            u[0] == orders[-1]["foundation"] and not u[1] for u in samples[-1]["units"]
        )
    return {
        "present_at_cutoff": present,
        "orders": orders,
        "first_foundation": started,
        "delay": started - orders[0]["tick"] if started is not None else None,
        "delayed_errors": errors,
    }
