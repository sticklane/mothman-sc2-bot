-- One suffix of the rolling jump history, including its newest visit.
-- Time is measured in game loops. Each additional visit costs one minute
-- of credit and elapsed loops replenish credit at the sustained rate.
def fits (count burst elapsed rate : Int) : Prop :=
  (count - burst) * 1344 ≤ elapsed * rate

-- Once the delay since the last jump earns a full visit, the scheduler
-- may resume even when a previous emergency burst exceeded the allowance.
def accepts (count burst elapsed rate delay : Int) : Prop :=
  1344 ≤ delay * rate ∨ fits (count + 1) burst (elapsed + delay) rate

theorem resumes (count burst elapsed rate delay : Int)
    (waited : 1344 ≤ delay * rate) : accepts count burst elapsed rate delay :=
  Or.inl waited

-- If the previous history was paced, either admission path preserves
-- every retained suffix. The singleton formed by a new visit fits too.
theorem extendsHistory (count burst elapsed rate delay : Int)
    (previous : fits count burst elapsed rate)
    (ok : accepts count burst elapsed rate delay) :
    fits (count + 1) burst (elapsed + delay) rate := by
  rcases ok with waited | fitsDirectly
  · unfold fits at *
    rw [Int.add_mul]
    omega
  · exact fitsDirectly

theorem firstVisit (burst rate : Int) (positive : 1 ≤ burst) :
    fits 1 burst 0 rate := by
  unfold fits
  rw [Int.zero_mul]
  omega

-- No sequence consisting only of paced rotations can exhaust the reserve.
-- This bound applies to any retained suffix, in particular the longest.
theorem reserve (count burst elapsed rate limit : Int)
    (room : 0 < rate) (profile : rate = limit - 4 - burst)
    (recent : elapsed < 1344) (ok : fits count burst elapsed rate) :
    count ≤ limit - 4 := by
  have bound := Int.mul_le_mul_of_nonneg_right (show elapsed ≤ 1344 by omega)
    (show 0 ≤ rate by omega)
  unfold fits at ok
  omega

-- With the default 62 jumps per minute, ten burst slots and four
-- emergency slots leave 48 per minute. No previous burst can make
-- this gate wait beyond 28 loops after the most recent jump.
theorem defaultRecovery (count elapsed delay : Int) (waited : 28 ≤ delay) :
    accepts count 10 elapsed 48 delay := by
  apply resumes
  omega
