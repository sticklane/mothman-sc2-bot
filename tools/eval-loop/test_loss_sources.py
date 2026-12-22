import shutil
import subprocess
import unittest
from collections import Counter
from pathlib import Path

from loss_sources import loss_sources, production
from pro_losses import attacks


class TestLossSources(unittest.TestCase):
    def test_modes_reused_tags_and_offensive_timeline(self):
        births = [
            [5, True, "SiegeTank", 1, 4, 7],
            [6, True, "SiegeTankSieged", 1, None, None],
            [7, False, "Probe", 2, 2, 6],
            [8, True, "SiegeTank", 1, 4, 7],
        ]
        self.assertEqual(production(births, ours=False), {"Probe": [157]})
        row = attacks({"births": births, "deaths": [
            [10, False, "Probe", "SiegeTankSieged"],
            [9, True, "SCV", "Zealot"],
            [10, False, "Stalker", "SiegeTank"],
            [5, False, "Probe", "SiegeTank"],
        ]})
        self.assertEqual(row["seen"], {"SiegeTank": [112, 179]})
        self.assertEqual(row["events"], {"SiegeTank": [[112, 50, 1, 1], [224, 225, 1, 2]]})

    def test_twelve_lings_die_at_once_in_the_mine_drill(self):
        deaths = [
            [265 / 22.4, True, "Zergling", "WidowMineBurrowed", 78, 88, 0, 0, tag]
            for tag in range(12)
        ]
        deaths.append([13, False, "Marine", "Zergling"])
        s = loss_sources(deaths, [])["sources"]
        self.assertEqual(list(s), ["WidowMine"])
        self.assertEqual(s["WidowMine"]["units"], 12)
        self.assertEqual(s["WidowMine"]["value"], 300)
        self.assertEqual(s["WidowMine"]["early"], 300)

    def test_worker_building_and_morph_values_distinguish_the_leaders(self):
        deaths = [
            [5, True, "DroneBurrowed", "PhotonCannon"],
            [6, True, "Drone", "PhotonCannon"],
            [28, True, "Zergling", "SiegeTank"],
            [29, True, "Zergling", "SiegeTankSieged"],
            [30, True, "Hydralisk", "SiegeTankSieged"],
            [30, True, "Hatchery", "Zealot"],
            [31, True, "RavagerCocoon", "Zealot"],
        ]
        halls = [
            {"ours": False, "phase": "main", "tick": 4},
            {"ours": True, "phase": "unfinished", "tick": 88},
            {"ours": True, "phase": "expansion", "tick": 672},
        ]
        r = loss_sources(deaths, halls)
        self.assertAlmostEqual(r["first_base"], 30)
        s = r["sources"]
        self.assertEqual(s["PhotonCannon"]["workers"], 2)
        self.assertEqual(s["SiegeTank"]["units"], 3)
        self.assertEqual(s["SiegeTank"]["early"], 50)
        self.assertEqual(s["SiegeTank"]["peak"], 30)
        self.assertEqual(s["SiegeTank"]["peak_value"], 150)
        self.assertEqual(s["Zealot"]["value"], 550)
        self.assertEqual(s["Zealot"]["buildings"], 1)
        self.assertEqual(s["Zealot"]["early"], 0)

    def test_later_wipe_does_not_hide_the_first_worker_raid(self):
        deaths = [
            (tick / 22.4, True, "Probe", "Marine")
            for tick in [10, 13, 999, 1000, 1000, 1001, 1003]
        ]
        halls = [{"ours": True, "phase": "main", "tick": 1000}]
        s = loss_sources(deaths, halls)["sources"]["Marine"]
        self.assertEqual(s["early_workers"], 3)
        self.assertEqual(s["spans"]["workers"]["amount"], 5)
        self.assertEqual(
            s["spans"]["early_workers"],
            {"first": 10, "last": 13, "amount": 2, "victims": {"Probe": 2}},
        )
        intact = loss_sources(deaths, [])["sources"]["Marine"]
        self.assertEqual(intact["early_workers"], 7)
        self.assertEqual(intact["spans"]["early_workers"], intact["spans"]["workers"])

    def test_peaks_cross_boundaries_and_count_only_contributing_victims(self):
        # 224 loops is ten seconds. The first two workers span a period
        # boundary. The last one ties their record but starts later.
        deaths = [
            (tick / 22.4, True, unit, "WidowMineBurrowed")
            for tick, unit in [
                (1200, "Thor"),
                (896, "SCV"),
                (672, "SCV"),
                (448, "SCV"),
                (447, "Marine"),
                (1200, "Pylon"),
            ]
        ]
        halls = [{"ours": True, "phase": "main", "tick": 672}]
        spans = loss_sources(deaths, halls)["sources"]["WidowMine"]["spans"]
        self.assertEqual(
            spans["workers"],
            {"first": 448, "last": 672, "amount": 2, "victims": {"SCV": 2}},
        )
        self.assertEqual(spans["early"]["amount"], 100)
        self.assertEqual(spans["value"]["amount"], 600)
        self.assertEqual(spans["value"]["victims"], {"Thor": 1, "Pylon": 1})
        self.assertEqual(spans["kills"]["amount"], 2)
        self.assertEqual(spans["units"]["first"], 447)

    def test_unknowns_and_summons_are_accounted_for(self):
        r = loss_sources(
            [
                [31, True, "SCV", "?"],
                [2, True, "SCV", None],
                [3, True, "Broodling", "Marine"],
                [4, True, "AutoTurret", "Marine"],
                [5, True, "Egg", "Marine"],
                [5, True, "FutureUnit", "Marine"],
            ],
            [],
        )
        self.assertEqual(r["excluded"], Counter(free=2, Egg=1, FutureUnit=1))
        self.assertEqual(list(r["sources"]), ["?"])
        self.assertEqual(r["sources"]["?"]["workers"], 2)
        self.assertEqual(r["sources"]["?"]["peak"], 0)

    @unittest.skipUnless(shutil.which("node"), "Node needed for dashboard tests")
    def test_early_leaders_ignore_unknown_sources_and_preserve_ties(self):
        template = Path(__file__).with_name("production_review.html").read_text()
        functions = template[
            template.index("const esc=") : template.index("if(data.games){")
        ]
        subprocess.run(
            [
                "node",
                "-e",
                functions
                + """
const assert = require('node:assert/strict')
function game(a,b) {
 return {threats:{sources:{
  WidowMine:{value:a,early:50,units:2,workers:0,buildings:0,peak:30,peak_value:50},
  Viking:{value:b,early:0,units:3,workers:0,buildings:0,peak:60,peak_value:b},
  '?':{value:900,early:900,units:5,workers:1,buildings:0,peak:0,peak_value:900}
 }}}
}
const loss=game(50,100)
assert.equal(changedLeader(loss),true)
const split=game(50,100)
split.threats.sources.WidowMine.workers=2
assert.equal(changedLeader(split,'workers'),true)
assert.equal(changedLeader(split,'kills'),false)
const shared=game(100,100)
shared.threats.sources.WidowMine.workers=1
assert.equal(changedLeader(shared,'workers'),false)
assert.deepEqual(leaderDifferences([split,shared,loss],'workers'),[1,2])
assert.deepEqual(leaderDifferences([split,shared,loss],'early'),[2,3])
assert.match(compareLeaders([split,shared,loss],'workers'),/aria-pressed="true">Worker kills · 1 of 2/)
assert.match(compareLeaders([loss],''),/disabled>Worker kills · 0 of 0/)
assert.equal(changedLeader(game(100,100)),false)
assert.equal(changedLeader({threats:{sources:{}}}),false)
assert.equal(leaders(sources([loss]),'workers'),'None credited')
assert.equal(leaders(sources([loss]),'early'),'Widow Mine · 50')
loss.key='42-1'
loss.sec=60
loss.threats.sources.WidowMine.spans={
 early:{first:448,last:672,amount:50,victims:{Zergling:2}}
}
loss.threats.sources.Viking.spans={value:{first:1344,last:1344,amount:100,victims:{Roach:1}}}
assert.match(gameLeaders(loss), /42-1.html#t0">0:20.*42-1.html#t30">0:30/)
assert.match(gameLeader(loss,'early',true), /href="#t0".*Zergling × 2/)
assert.match(gameLeader(loss,'value',true), /href="#t30">1:00.*Roach × 1/)
assert.doesNotMatch(gameLeader(loss,'workers',true), /href/)
const both=sources([loss,game(100,100)])
assert.equal(both.find(s=>s.name==='Viking').tops.value,2)
assert.equal(both.find(s=>s.name==='WidowMine').tops.value,1)
assert.equal(leaders(both,'value'),'Viking · 200')
const buildings=game(50,100)
buildings.threats.sources.WidowMine.buildings=2
assert.deepEqual(gameTops(buildings).kills,['WidowMine'])
assert.deepEqual(gameTops(buildings).units,['Viking'])
assert.deepEqual(gameTops(buildings).workers,[])
assert.deepEqual(gameTops(game(100,100)).value,['WidowMine','Viking'])
assert.match(creditNote(game(100,100),'value'),/Could break the tie/)
assert.match(creditNote(game(50,100),'value'),/900 unattributed · Could change the leader/)
assert.match(creditNote(game(50,950),'value'),/Could tie/)
assert.equal(creditNote(game(50,951),'value'),'')
assert.match(gameLeader(game(50,100),'workers',true),/No known attacker/)
const cases=[game(10,20),game(30,40),game(40,40)]
assert.deepEqual(rankedGames(cases,'value'),[cases[1],cases[2],cases[0]])
assert.equal(cases[0].threats.sources.Viking.value,20)
assert.deepEqual(rankedGames(cases,''),cases)
assert.deepEqual(rankedGames([loss,buildings],'kills'),[buildings,loss])
assert.match(compactGames([loss]),/42-1.html#sources.*Viking · <b>100.*Could change the leader/)
assert.ok(compactGames([cases[2]]).includes('Widow Mine / Viking · <b>40'))
assert.equal(topAmount({threats:{sources:{}}},'workers'),0)
assert.equal(leaders(sources([buildings]),'kills'),'Widow Mine · 4')
assert.match(frequency(both),/data-unit="Viking" data-metric="value"[^>]*>2</)
assert.doesNotMatch(frequency(both),/data-unit="[?]"|data-metric="workers"/)
function raid(id,n) {
 const g=game(500,900)
 Object.assign(g,{id,key:id+'-2',sec:90,name:'Us',enemy:'Them',outcome:'WIN'})
 for(const [name,total,amount] of [['WidowMine',10,n],['Viking',12,4],['?',20,20]]){
  Object.assign(g.threats.sources[name],{workers:total,units:total,spans:{
   workers:{first:650,last:680,amount,victims:{Drone:amount}}
  }})
 }
 return g
}
const big=raid(12,8),tie=raid(11,4),small=raid(10,2)
assert.deepEqual(gameTops(big).peakWorkers,['WidowMine'])
assert.deepEqual(gameTops(tie).peakWorkers,['WidowMine','Viking'])
assert.deepEqual(leaderDifferences([big,tie,small,split],'peakWorkers'),[1,3])
assert.match(gameLeader(big,'workers',true),/Viking · 12.*Top 10s · Widow Mine.*Drone × 8/)
assert.match(gameLeaders(big),/Top 10s · Widow Mine.*12-2.html#t0.*12-2.html#t30/)
assert.doesNotMatch(gameLeader(small,'workers',true),/Top 10s/)
const ranked=attackerPeaks([small,loss,big,tie],'WidowMine','workers')
assert.match(ranked,/12-2.html#sources.*Drone × 8.*11-2.html#sources.*10-2.html#sources.*Drone × 2/)
assert.doesNotMatch(ranked,/42-1.html/)
assert.match(attackerPeaks([big],'WidowMine','value'),/No credited losses/)
const earlier=raid(17,8)
earlier.threats.first_base=30
const mine=earlier.threats.sources.WidowMine
mine.early_workers=3
mine.spans.early_workers={first:550,last:575,amount:2,victims:{Drone:2}}
earlier.threats.sources.Viking.early_workers=1
assert.deepEqual(leaderDifferences([earlier,loss],'early_workers'),[1,1])
assert.match(gameLeader(earlier,'early_workers',true),/Widow Mine · 3.*Drone × 2/)
const exported=leaderCSV([{...earlier,enemy:'  =f("x",1)'},{...cases[2],enemy:'Friend'}],{Friend:{}})
assert.ok(exported.startsWith('\uFEFF"Replay side"'))
const [header,external,internal,end]=exported.split('\\r\\n')
assert.match(header,/Workers killed before first base loss - Leader total/)
assert.ok(external.includes(`"'  =f(""x"",1)","External"`))
assert.ok(external.includes('"WidowMine","3","0","","WidowMine 2 at 0:24 to 0:25"'))
assert.ok(internal.includes('"Friend","Internal"'))
assert.ok(internal.includes('"WidowMine / Viking","40","900","Could break the tie"'))
assert.equal(end,'')
assert.match(attackerPeaks([earlier,big],'WidowMine','early_workers'),/17-2.html#t0.*Drone × 2.*Before.*<td>3</)
const span=big.threats.sources.WidowMine.spans.workers
assert.equal(baseTiming(big,span),'No completed base lost')
big.threats.first_base=680/22.4
assert.match(baseTiming(big,span),/^During/)
big.threats.first_base=649/22.4
assert.match(baseTiming(big,span),/^After/)
big.threats.first_base=681/22.4
assert.match(baseTiming(big,span),/^Before/)
const opts={seconds:60,metric:'value',start:0,count:7,half:5,year:2025}
const context={opening:'Gateway first',matchup:'TvP',end:8000}
const events={Marine:[[1343,25,0,1],[1344,50,1,1],[6720,100,2,2,50,40]]}
const us={...context,threats:{sources:{Marine:{timeline:events.Marine}}},
 seen:{Marine:[1200,3000]},attacks:{seen:{Marine:[1000]},events:{}}}
const refs=[{...context,key:'x',year:2025,side:1,events:{},seen:{Marine:[10]}},
 {...context,key:'x',year:2025,side:2,matchup:'PvT',events,seen:{Marine:[10]}}]
const cells=lossGrid([us],refs,opts).lines[0].cells
assert.deepEqual(cells.map(c=>c.total),[25,50,0,0,0,100,0])
assert.equal(cells[5].gap,50)
assert.equal(cells[6].gap,null)
const off=lossGrid([us],refs,{...opts,attack:true,metric:'workers'})
assert.equal(off.lines[0].cells[5].gap,1)
assert.equal(off.patterns.length,0)
const cohort=Array.from({length:5},(_,i)=>refs.map(r=>({...r,key:'match'+i}))).flat()
const repeat=lossGrid(Array(6).fill(us),cohort,{...opts,attack:true,metric:'workers'})
const pattern=repeat.patterns.find(c=>c.i===5)
assert.equal(pattern.pro.hits,5)
assert.equal(pattern.pro.raw,10)
assert.equal(pattern.bot.hits,0)
assert.equal(pattern.rateDiff,1)
assert.deepEqual(off.cases.find(c=>c.i===5).pro.point,[50,40])
assert.equal(lossGrid([us],refs,{...opts,year:2026}).lines[0].cells[5].gap,null)
const sizes=lossGrid([us],refs,{...opts,sizeMatch:true})
assert.equal(sizes.lines[0].cells[1].matched,1)
assert.equal(sizes.lines[0].cells[5].gap,null)
assert.equal(sizes.unmatched[0].bot.built,2)
assert.equal(lossGrid([us],[{...refs[0],opening:'Forge first'}],opts).cases.length,0)
""",
            ],
            check=True,
        )
