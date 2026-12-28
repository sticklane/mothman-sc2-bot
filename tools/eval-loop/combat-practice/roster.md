# Combat roster audit

Professional fold **test** compared with historical Rust ladder contacts.

Every actor observed in the input files appears under each matchup of its observed race, even if absent in this fold. The JSON inventories every observed context and its support. A matchup or actor with no rows is an explicit gap. Eligible actor types absent across both cohorts and contact-label exclusions are listed below.

Actions appear in this order **target / point attack / close / back / side / hold / Blink**. Support columns give games / actor rows / order votes. One order contributes one vote divided across its labeled actors, and fractional votes stay fractional after filtering.

Matching uses ordered matchup, actor type, nearest sampled enemy type and distance at 0 to under 4, 4 to under 8, and 8 to 12 map units. A cell needs at least two pro games and three pro votes. The matched pro mix is reweighted to the Rust votes in the same cells. The thin flag indicates fewer than eight matched Rust games, fewer than 40 matched Rust votes or lower than 20% Rust vote coverage. Thin rows are retained.

| Race | Raw Rust | Matched Rust | Matched pro support | Rust coverage | Rust action mix | Matched pro action mix |
| --- | ---: | ---: | ---: | ---: | --- | --- |
| Terran | 179 / 7,707 / 5,116.0 | 103 / 3,866 / 2,646.1 | 86 / 5,246 / 608.0 | 51.7% | 68.4% / 10.5% / 3.6% / 12.5% / 5.0% / 0.0% / 0.0% | 4.6% / 46.5% / 14.3% / 21.4% / 12.2% / 1.0% / 0.0% |
| Protoss | 172 / 3,904 / 3,264.0 | 168 / 2,988 / 2,507.3 | 130 / 7,918 / 1,359.4 | 76.8% | 67.1% / 10.8% / 2.4% / 15.6% / 4.2% / 0.0% / 0.0% | 8.8% / 34.7% / 10.1% / 26.2% / 9.9% / 0.2% / 10.0% |
| Zerg | 192 / 8,825 / 6,284.0 | 191 / 5,447 / 3,985.7 | 68 / 4,634 / 653.1 | 63.4% | 76.6% / 9.1% / 2.8% / 7.6% / 3.9% / 0.0% / 0.0% | 4.7% / 45.1% / 8.4% / 25.9% / 15.9% / 0.0% / 0.0% |

## Terran

### TvT

Rust coverage **0.8%**. Raw Rust 82 / 2,829 / 1,843.0. Matched Rust 6 / 15 / 14.0. Matched pro support 2 / 21 / 6.1.

Matched Rust action mix 71.4% / 7.1% / 0.0% / 14.3% / 7.1% / 0.0% / 0.0%.

Matched pro action mix 0.0% / 14.0% / 0.0% / 86.0% / 0.0% / 0.0% / 0.0%.

| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| Siege Tank Sieged | 0 / 0 / 0.0 | 1 / 1 / 1.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0.0% | n/a | n/a | no matched contexts (1), no pro (1), no pro rows (1) |
| Siege Tank | 2 / 4 / 1.6 | 9 / 14 / 12.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0.0% | n/a | n/a | no matched contexts (1), no pro (10), no rust (3) |
| Viking Assault | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Viking Fighter | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Marine | 2 / 48 / 10.2 | 81 / 2,371 / 1,537.4 | 2 / 18 / 3.1 | 1 / 3 / 2.5 | 0.2% | 100.0% / 0.0% / 0.0% / 0.0% / 0.0% / 0.0% / 0.0% | 0.0% / 78.4% / 0.0% / 21.6% / 0.0% / 0.0% / 0.0% | matched low rust support (1), no pro (37), no rust (3), pro below match threshold (5), thin matched coverage (1) |
| Reaper | 2 / 21 / 12.2 | 54 / 443 / 292.2 | 2 / 3 / 3.0 | 5 / 12 / 11.5 | 3.9% | 65.2% / 8.7% / 0.0% / 17.4% / 8.7% / 0.0% / 0.0% | 0.0% / 0.0% / 0.0% / 100.0% / 0.0% / 0.0% / 0.0% | no pro (20), no rust (1), pro below match threshold (5), thin matched coverage (1) |
| Ghost | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Marauder | 1 / 1 / 0.1 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (1), no rust rows (1) |
| Thor | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Hellion | 2 / 36 / 15.7 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (12), no rust rows (1) |
| Banshee | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Battlecruiser | 1 / 1 / 1.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (1), no rust rows (1) |
| Hellbat | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Widow Mine | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Widow Mine Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Liberator | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Thor Ap | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Cyclone | 2 / 16 / 10.2 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (10), no rust rows (1) |
| Liberator Ag | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |

### TvP

Rust coverage **86.2%**. Raw Rust 38 / 1,569 / 1,044.0. Matched Rust 38 / 1,348 / 900.0. Matched pro support 55 / 3,336 / 349.7.

Matched Rust action mix 69.9% / 12.1% / 2.4% / 12.4% / 3.1% / 0.0% / 0.0%.

Matched pro action mix 6.2% / 44.4% / 14.6% / 24.4% / 10.3% / 0.0% / 0.0%.

| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| Siege Tank Sieged | 17 / 36 / 9.9 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (8), no rust rows (1) |
| Siege Tank | 16 / 33 / 9.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (9), no rust rows (1) |
| Viking Assault | 6 / 18 / 1.7 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (4), no rust rows (1) |
| Viking Fighter | 25 / 359 / 39.6 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (29), no rust rows (1) |
| Marine | 54 / 3,636 / 352.5 | 38 / 1,239 / 798.6 | 53 / 3,247 / 303.6 | 38 / 1,144 / 747.4 | 93.6% | 68.3% / 11.8% / 2.5% / 14.3% / 3.1% / 0.0% / 0.0% | 6.0% / 50.6% / 13.9% / 21.4% / 8.2% / 0.0% / 0.0% | matched low rust support (3), no pro (3), no rust (26), pro below match threshold (7) |
| Reaper | 29 / 105 / 53.2 | 29 / 330 / 245.4 | 28 / 89 / 46.1 | 21 / 204 / 152.6 | 62.2% | 78.2% / 13.3% / 2.0% / 3.3% / 3.3% / 0.0% / 0.0% | 7.4% / 14.3% / 18.2% / 39.3% / 20.8% / 0.0% / 0.0% | matched low rust support (3), no pro (5), no rust (2), pro below match threshold (6) |
| Ghost | 21 / 692 / 55.9 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (28), no rust rows (1) |
| Marauder | 46 / 2,940 / 266.4 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (40), no rust rows (1) |
| Thor | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Hellion | 28 / 77 / 36.9 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (11), no rust rows (1) |
| Banshee | 13 / 62 / 23.9 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (12), no rust rows (1) |
| Battlecruiser | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Hellbat | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Widow Mine | 8 / 10 / 6.1 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (7), no rust rows (1) |
| Widow Mine Burrowed | 25 / 78 / 20.8 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (13), no rust rows (1) |
| Liberator | 4 / 7 / 1.6 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (5), no rust rows (1) |
| Thor Ap | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Cyclone | 17 / 39 / 16.1 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (12), no rust rows (1) |
| Liberator Ag | 12 / 31 / 7.1 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (10), no rust rows (1) |

### TvZ

Rust coverage **77.7%**. Raw Rust 59 / 3,309 / 2,229.0. Matched Rust 59 / 2,503 / 1,732.1. Matched pro support 29 / 1,889 / 252.3.

Matched Rust action mix 67.6% / 9.8% / 4.2% / 12.5% / 5.9% / 0.0% / 0.0%.

Matched pro action mix 3.8% / 47.8% / 14.3% / 19.2% / 13.3% / 1.6% / 0.0%.

| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| Siege Tank Sieged | 14 / 44 / 12.7 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (14), no rust rows (1) |
| Siege Tank | 11 / 40 / 7.4 | 6 / 6 / 5.5 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0.0% | n/a | n/a | no matched contexts (1), no pro (2), no rust (15), pro below match threshold (1) |
| Viking Assault | 2 / 7 / 1.7 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (3), no rust rows (1) |
| Viking Fighter | 4 / 57 / 9.9 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (14), no rust rows (1) |
| Marine | 29 / 2,191 / 220.5 | 59 / 2,912 / 1,939.8 | 28 / 1,790 / 180.8 | 59 / 2,373 / 1,635.4 | 84.3% | 68.0% / 10.0% / 4.4% / 11.7% / 5.9% / 0.0% / 0.0% | 3.7% / 48.3% / 14.6% / 18.5% / 13.2% / 1.7% / 0.0% | matched low rust support (1), no pro (14), no rust (9), pro below match threshold (15) |
| Reaper | 21 / 112 / 75.4 | 45 / 391 / 283.7 | 21 / 99 / 71.4 | 32 / 130 / 96.7 | 34.1% | 61.1% / 5.9% / 1.0% / 25.8% / 6.2% / 0.0% / 0.0% | 5.7% / 38.8% / 9.6% / 31.0% / 14.9% / 0.0% / 0.0% | matched low rust support (1), no pro (28), pro below match threshold (6) |
| Ghost | 6 / 59 / 7.5 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (14), no rust rows (1) |
| Marauder | 17 / 596 / 62.1 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (33), no rust rows (1) |
| Thor | 1 / 1 / 0.1 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (1), no rust rows (1) |
| Hellion | 21 / 468 / 105.8 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (29), no rust rows (1) |
| Banshee | 10 / 70 / 26.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (20), no rust rows (1) |
| Battlecruiser | 1 / 6 / 3.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (4), no rust rows (1) |
| Hellbat | 8 / 79 / 17.4 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (25), no rust rows (1) |
| Widow Mine | 2 / 4 / 1.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (4), no rust rows (1) |
| Widow Mine Burrowed | 12 / 71 / 13.9 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (23), no rust rows (1) |
| Liberator | 5 / 19 / 7.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (10), no rust rows (1) |
| Thor Ap | 3 / 14 / 0.9 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (7), no rust rows (1) |
| Cyclone | 7 / 370 / 53.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (32), no rust rows (1) |
| Liberator Ag | 8 / 44 / 6.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (15), no rust rows (1) |


## Protoss

### PvT

Rust coverage **79.0%**. Raw Rust 74 / 1,318 / 1,113.0. Matched Rust 73 / 1,047 / 879.4. Matched pro support 56 / 3,436 / 604.3.

Matched Rust action mix 70.1% / 13.9% / 2.0% / 10.8% / 3.2% / 0.0% / 0.0%.

Matched pro action mix 10.2% / 29.2% / 12.6% / 28.6% / 12.5% / 0.4% / 6.5%.

| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| Colossus | 27 / 178 / 46.4 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (18), no rust rows (1) |
| Mothership | 1 / 3 / 0.5 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (3), no rust rows (1) |
| Zealot | 41 / 1,577 / 214.4 | 69 / 521 / 437.3 | 40 / 1,161 / 167.0 | 60 / 424 / 357.5 | 81.7% | 81.3% / 13.0% / 1.3% / 3.1% / 1.4% / 0.0% / 0.0% | 11.1% / 35.7% / 12.5% / 27.6% / 12.3% / 0.8% / 0.0% | matched low rust support (2), no pro (7), no rust (20), pro below match threshold (8) |
| Stalker | 55 / 2,794 / 513.3 | 68 / 632 / 529.9 | 55 / 2,275 / 437.3 | 67 / 623 / 521.9 | 98.5% | 62.5% / 14.5% / 2.5% / 16.2% / 4.4% / 0.0% / 0.0% | 9.5% / 24.8% / 12.6% / 29.3% / 12.7% / 0.1% / 11.0% | matched low rust support (7), no rust (21), pro below match threshold (7) |
| High Templar | 11 / 46 / 15.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (13), no rust rows (1) |
| Dark Templar | 7 / 13 / 7.1 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (8), no rust rows (1) |
| Sentry | 31 / 128 / 18.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (29), no rust rows (1) |
| Phoenix | 4 / 23 / 13.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (6), no rust rows (1) |
| Carrier | 1 / 8 / 1.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (3), no rust rows (1) |
| Void Ray | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Immortal | 16 / 42 / 8.5 | 34 / 165 / 145.8 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0.0% | n/a | n/a | no matched contexts (1), no pro (15), no rust (4), pro below match threshold (11) |
| Archon | 9 / 39 / 4.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (15), no rust rows (1) |
| Adept | 36 / 82 / 50.6 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (22), no rust rows (1) |
| Oracle | 4 / 13 / 9.2 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (9), no rust rows (1) |
| Tempest | 3 / 56 / 6.8 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (9), no rust rows (1) |
| Disruptor | 11 / 73 / 24.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (14), no rust rows (1) |

### PvP

Rust coverage **84.9%**. Raw Rust 40 / 676 / 572.0. Matched Rust 39 / 576 / 485.8. Matched pro support 41 / 2,794 / 495.0.

Matched Rust action mix 81.1% / 5.1% / 0.8% / 10.9% / 2.1% / 0.0% / 0.0%.

Matched pro action mix 9.7% / 40.7% / 12.7% / 22.6% / 6.6% / 0.3% / 7.3%.

| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| Colossus | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Mothership | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Zealot | 18 / 339 / 40.3 | 39 / 234 / 205.1 | 17 / 242 / 28.5 | 36 / 189 / 167.1 | 81.5% | 87.9% / 6.1% / 1.2% / 3.0% / 1.8% / 0.0% / 0.0% | 0.1% / 64.8% / 11.6% / 18.9% / 2.7% / 0.0% / 1.9% | no pro (8), no rust (10), pro below match threshold (9) |
| Stalker | 41 / 2,667 / 489.3 | 33 / 373 / 305.6 | 41 / 2,418 / 430.5 | 30 / 340 / 276.4 | 90.5% | 75.1% / 5.0% / 0.7% / 16.6% / 2.5% / 0.0% / 0.0% | 14.1% / 27.0% / 12.4% / 25.2% / 9.4% / 0.3% / 11.8% | matched low rust support (3), no pro (6), no rust (16), pro below match threshold (5) |
| High Templar | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Dark Templar | 3 / 8 / 5.8 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (4), no rust rows (1) |
| Sentry | 37 / 266 / 61.2 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (26), no rust rows (1) |
| Phoenix | 4 / 18 / 6.2 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (10), no rust rows (1) |
| Carrier | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Void Ray | 2 / 2 / 2.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (2), no rust rows (1) |
| Immortal | 34 / 233 / 68.8 | 14 / 69 / 61.3 | 33 / 134 / 36.0 | 12 / 47 / 42.3 | 69.0% | 92.9% / 2.4% / 0.0% / 4.7% / 0.0% / 0.0% / 0.0% | 18.6% / 35.6% / 19.5% / 20.1% / 4.2% / 1.9% / 0.0% | matched low rust support (3), no rust (19), pro below match threshold (5) |
| Archon | 8 / 76 / 13.7 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (15), no rust rows (1) |
| Adept | 32 / 257 / 75.4 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (23), no rust rows (1) |
| Oracle | 8 / 19 / 16.8 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (9), no rust rows (1) |
| Tempest | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Disruptor | 3 / 7 / 5.6 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (4), no rust rows (1) |

### PvZ

Rust coverage **72.3%**. Raw Rust 58 / 1,910 / 1,579.0. Matched Rust 56 / 1,365 / 1,142.1. Matched pro support 33 / 1,688 / 260.0.

Matched Rust action mix 58.7% / 10.8% / 3.3% / 21.3% / 5.9% / 0.0% / 0.0%.

Matched pro action mix 7.4% / 36.5% / 7.1% / 25.9% / 9.2% / 0.0% / 13.8%.

| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| Colossus | 1 / 3 / 0.2 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (2), no rust rows (1) |
| Mothership | 5 / 11 / 1.6 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (11), no rust rows (1) |
| Zealot | 25 / 326 / 59.9 | 57 / 418 / 360.4 | 23 / 196 / 38.3 | 50 / 222 / 194.8 | 54.1% | 76.6% / 8.2% / 4.1% / 6.2% / 4.9% / 0.0% / 0.0% | 4.2% / 52.5% / 1.6% / 23.7% / 18.1% / 0.0% / 0.0% | no pro (12), no rust (8), pro below match threshold (15) |
| Stalker | 30 / 1,488 / 212.5 | 54 / 1,312 / 1,077.0 | 30 / 1,332 / 190.6 | 54 / 1,067 / 884.9 | 82.2% | 53.4% / 11.8% / 3.2% / 25.3% / 6.4% / 0.0% / 0.0% | 8.6% / 31.8% / 8.7% / 25.7% / 7.4% / 0.0% / 17.9% | no pro (8), no rust (9), pro below match threshold (14) |
| High Templar | 15 / 136 / 36.9 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (23), no rust rows (1) |
| Dark Templar | 1 / 1 / 1.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (1), no rust rows (1) |
| Sentry | 15 / 77 / 9.9 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (20), no rust rows (1) |
| Phoenix | 4 / 24 / 6.7 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (11), no rust rows (1) |
| Carrier | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Void Ray | 4 / 12 / 5.7 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (12), no rust rows (1) |
| Immortal | 20 / 267 / 46.4 | 21 / 180 / 141.6 | 19 / 160 / 31.1 | 19 / 76 / 62.3 | 44.0% | 79.1% / 4.8% / 3.2% / 11.2% / 1.6% / 0.0% / 0.0% | 0.7% / 52.1% / 2.0% / 37.3% / 8.0% / 0.0% / 0.0% | matched low rust support (3), no pro (10), no rust (9), pro below match threshold (12) |
| Archon | 20 / 145 / 28.5 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (31), no rust rows (1) |
| Adept | 25 / 197 / 56.5 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (19), no rust rows (1) |
| Oracle | 26 / 129 / 81.4 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (21), no rust rows (1) |
| Tempest | 9 / 155 / 37.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (23), no rust rows (1) |
| Disruptor | 1 / 4 / 1.4 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (2), no rust rows (1) |


## Zerg

### ZvT

Rust coverage **76.9%**. Raw Rust 53 / 1,929 / 1,373.0. Matched Rust 53 / 1,510 / 1,055.5. Matched pro support 29 / 1,791 / 278.9.

Matched Rust action mix 78.7% / 12.9% / 2.0% / 4.7% / 1.7% / 0.0% / 0.0%.

Matched pro action mix 9.5% / 39.9% / 8.1% / 29.9% / 12.5% / 0.0% / 0.0%.

| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| Baneling | 13 / 107 / 23.3 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (27), no rust rows (1) |
| Zergling | 27 / 1,924 / 233.6 | 51 / 729 / 458.9 | 27 / 1,457 / 180.4 | 51 / 698 / 438.5 | 95.5% | 79.4% / 11.7% / 2.4% / 4.2% / 2.3% / 0.0% / 0.0% | 8.6% / 36.7% / 13.3% / 25.4% / 16.0% / 0.0% / 0.0% | matched low rust support (5), no pro (3), no rust (28), pro below match threshold (7) |
| Hydralisk | 5 / 216 / 23.2 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (19), no rust rows (1) |
| Mutalisk | 3 / 63 / 11.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (13), no rust rows (1) |
| Ultralisk | 8 / 137 / 26.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (26), no rust rows (1) |
| Roach | 17 / 367 / 64.9 | 50 / 1,151 / 865.1 | 17 / 237 / 44.4 | 49 / 783 / 588.0 | 68.0% | 77.4% / 14.4% / 1.6% / 5.3% / 1.3% / 0.0% / 0.0% | 10.4% / 41.5% / 4.4% / 33.3% / 10.4% / 0.0% / 0.0% | no pro (13), no rust (7), pro below match threshold (17) |
| Infestor | 13 / 45 / 19.1 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (18), no rust rows (1) |
| Corruptor | 4 / 68 / 11.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (15), no rust rows (1) |
| Brood Lord | 2 / 16 / 12.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (9), no rust rows (1) |
| Baneling Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Drone Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Roach Burrowed | 3 / 9 / 2.1 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (5), no rust rows (1) |
| Zergling Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Queen | 27 / 232 / 120.0 | 20 / 49 / 49.0 | 22 / 97 / 54.1 | 14 / 29 / 29.0 | 59.2% | 96.6% / 0.0% / 3.4% / 0.0% / 0.0% / 0.0% / 0.0% | 4.4% / 56.1% / 5.6% / 31.0% / 2.8% / 0.0% / 0.0% | matched low rust support (3), no pro (6), no rust (22), pro below match threshold (6), thin matched coverage (1) |
| Infestor Burrowed | 4 / 11 / 6.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (7), no rust rows (1) |
| Swarm Host | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Lurker Mp | 1 / 4 / 2.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (1), no rust rows (1) |
| Lurker Mp Burrowed | 1 / 4 / 1.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (2), no rust rows (1) |
| Ravager | 17 / 426 / 70.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (39), no rust rows (1) |

### ZvP

Rust coverage **73.4%**. Raw Rust 52 / 2,204 / 1,597.0. Matched Rust 52 / 1,569 / 1,171.6. Matched pro support 34 / 2,286 / 282.9.

Matched Rust action mix 73.1% / 8.8% / 2.1% / 12.2% / 3.8% / 0.0% / 0.0%.

Matched pro action mix 5.2% / 40.5% / 9.5% / 32.3% / 12.5% / 0.0% / 0.0%.

| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| Baneling | 3 / 23 / 5.7 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (7), no rust rows (1) |
| Zergling | 33 / 1,976 / 205.3 | 46 / 936 / 628.7 | 33 / 1,620 / 172.7 | 45 / 819 / 558.5 | 88.8% | 84.1% / 7.4% / 2.0% / 3.8% / 2.6% / 0.0% / 0.0% | 5.8% / 33.0% / 9.8% / 35.3% / 16.1% / 0.0% / 0.0% | matched low rust support (2), no pro (1), no rust (19), pro below match threshold (12) |
| Hydralisk | 14 / 728 / 77.6 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (31), no rust rows (1) |
| Mutalisk | 4 / 114 / 18.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (10), no rust rows (1) |
| Ultralisk | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Roach | 23 / 942 / 97.9 | 51 / 1,252 / 952.3 | 22 / 569 / 65.8 | 50 / 737 / 600.1 | 63.0% | 62.8% / 10.3% / 1.8% / 20.1% / 5.0% / 0.0% / 0.0% | 4.6% / 47.5% / 9.3% / 29.5% / 9.1% / 0.0% / 0.0% | no pro (5), no rust (14), pro below match threshold (18) |
| Infestor | 1 / 2 / 1.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (2), no rust rows (1) |
| Corruptor | 7 / 148 / 24.6 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (24), no rust rows (1) |
| Brood Lord | 3 / 26 / 7.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (7), no rust rows (1) |
| Baneling Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Drone Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Roach Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Zergling Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Queen | 32 / 238 / 120.8 | 13 / 16 / 16.0 | 20 / 97 / 44.4 | 11 / 13 / 13.0 | 81.2% | 76.9% / 0.0% / 15.4% / 7.7% / 0.0% / 0.0% / 0.0% | 7.7% / 40.7% / 5.6% / 34.2% / 11.8% / 0.0% / 0.0% | matched low rust support (2), no rust (23), pro below match threshold (3), thin matched coverage (1) |
| Infestor Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Swarm Host | 1 / 4 / 3.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (3), no rust rows (1) |
| Lurker Mp | 5 / 23 / 4.2 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (9), no rust rows (1) |
| Lurker Mp Burrowed | 7 / 61 / 12.2 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (18), no rust rows (1) |
| Ravager | 20 / 484 / 58.7 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (41), no rust rows (1) |

### ZvZ

Rust coverage **53.1%**. Raw Rust 87 / 4,692 / 3,314.0. Matched Rust 86 / 2,368 / 1,758.7. Matched pro support 5 / 557 / 91.3.

Matched Rust action mix 77.6% / 7.0% / 3.8% / 6.2% / 5.3% / 0.0% / 0.0%.

Matched pro action mix 1.5% / 51.3% / 7.7% / 19.1% / 20.2% / 0.0% / 0.0%.

| Actor | Raw pro | Raw Rust | Matched pro support | Matched Rust | Rust coverage | Rust action mix | Matched pro action mix | Flags |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |
| Baneling | 4 / 8 / 6.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (3), no rust rows (1) |
| Zergling | 4 / 383 / 77.3 | 83 / 1,351 / 873.5 | 4 / 369 / 71.4 | 80 / 808 / 565.7 | 64.8% | 83.2% / 5.7% / 4.1% / 3.2% / 3.9% / 0.0% / 0.0% | 4.7% / 30.0% / 13.0% / 31.5% / 20.7% / 0.0% / 0.0% | no pro (22), no rust (1), pro below match threshold (4) |
| Hydralisk | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Mutalisk | 1 / 1 / 1.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (1), no rust rows (1) |
| Ultralisk | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Roach | 4 / 243 / 27.1 | 83 / 3,276 / 2,375.5 | 4 / 188 / 19.9 | 78 / 1,560 / 1,193.0 | 50.2% | 74.9% / 7.7% / 3.7% / 7.6% / 6.0% / 0.0% / 0.0% | 0.0% / 61.5% / 5.2% / 13.3% / 20.0% / 0.0% / 0.0% | no pro (26), no rust (2), pro below match threshold (9) |
| Infestor | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Corruptor | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Brood Lord | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Baneling Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Drone Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Roach Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Zergling Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Queen | 5 / 24 / 15.0 | 38 / 65 / 65.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0.0% | n/a | n/a | no matched contexts (1), no pro (7), no rust (4), pro below match threshold (6) |
| Infestor Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Swarm Host | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Lurker Mp | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Lurker Mp Burrowed | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no pro rows (1), no rust rows (1) |
| Ravager | 3 / 37 / 4.6 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | 0 / 0 / 0.0 | n/a | n/a | n/a | no matched contexts (1), no rust (7), no rust rows (1) |

## Coverage limitations

Unobserved eligible types in these inputs include Baneling Burrowed, Drone Burrowed, Hydralisk Burrowed, Zergling Burrowed, Queen Burrowed, Ultralisk Burrowed.

The extractor excludes these vocabulary types from actor labeling Scv, Medivac, Raven, Warp Prism, Observer, Probe, Drone, Overlord, Overseer, Warp Prism Phasing, Viper, Overlord Transport, Observer Siege Mode, Overseer Siege Mode.

The denominator contains extracted orders, so it omits passive frames, automatic acquisition without an order, and unlabeled spells. Point attack gives an order destination and direct target gives a selected unit. These labels do not establish actual firing, damage, command acceptance, vision, or effects of a changed policy. Sparse tracker snapshots, up to 36 loops before an order, also omit contact geometry. Within one match cell, support geometry, health, cooldown, prior action, tech, and terrain can differ. Historical Rust and professional inputs use different patches and possibly different extraction and decision cadences. Repeated commands from one replay are dependent. Large gaps describe these cohorts and do not establish optimal policy.
