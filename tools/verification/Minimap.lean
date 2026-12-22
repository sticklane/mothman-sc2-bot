-- Per squad, newest proposal first. A snapshot includes the last click
-- time, aim and remaining waypoints. Only a matching command commits it.
structure Snapshot where
  frame : Int
  aim : Int × Int
  route : List (Int × Int)
  deriving DecidableEq

structure Receipt where
  actor : Bool
  ability : Bool
  point : Bool
  queue : Bool
  exactX : Bool
  exactY : Bool
  gridX : Bool
  gridY : Bool

def sent (r : Receipt) : Bool :=
  r.actor && r.ability && r.point && r.queue &&
    ((r.exactX && r.exactY) || (r.gridX && r.gridY))

-- Each entry holds the state saved immediately before a proposal.
def settle (now : Snapshot) : List (Receipt × Snapshot) → Snapshot
  | [] => now
  | (r, prev) :: rest => if sent r then now else settle prev rest

theorem rejected (r : Receipt) (h : sent r = false) (now prev : Snapshot) (rest) :
    settle now ((r, prev) :: rest) = settle prev rest := by
  simp [settle, h]

theorem admitted (r : Receipt) (h : sent r = true) (now prev : Snapshot) (rest) :
    settle now ((r, prev) :: rest) = now := by
  simp [settle, h]

-- Build the implementation's undo stack and compare with an independent
-- forward rule that simply skips rejected writes.
def run (s : Snapshot) (stack : List (Receipt × Snapshot)) :
    List (Receipt × Snapshot) → Snapshot
  | [] => settle s stack
  | (r, next) :: rest => run next ((r, s) :: stack) rest

def committed (s : Snapshot) : List (Receipt × Snapshot) → Snapshot
  | [] => s
  | (r, next) :: rest => committed (if sent r then next else s) rest

theorem agrees (actions) (s : Snapshot) (stack) :
    run s stack actions = committed (settle s stack) actions := by
  induction actions generalizing s stack with
  | nil => rfl
  | cons a rest ih =>
    obtain ⟨r, next⟩ := a
    rw [run, ih, committed, settle]

theorem no_false_cooldown (r : Receipt) (h : sent r = false)
    (s next : Snapshot) (frame gap : Int) :
    frame - (run s [] [(r, next)]).frame ≥ gap ↔ frame - s.frame ≥ gap := by
  simp [run, settle, h]

def main : IO Unit := do
  for n in [:256] do
    let b := n.testBit
    let r : Receipt := ⟨b 0, b 1, b 2, b 3, b 4, b 5, b 6, b 7⟩
    IO.println s!"({n} {if sent r then 1 else 0})"
