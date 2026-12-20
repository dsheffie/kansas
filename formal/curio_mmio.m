-- curio_mmio.m: can the register path of the RTL 53C94 and its DBDMA channel
-- deadlock against the engine's snoops?  (DBDMA_RTL_PLAN.md, "Contract for 2c")
--
-- The L2 takes a snoop only while it holds no uncached access.  A store to
-- channel 0 may start a descriptor walk, and each access of the walk needs a
-- snoop.  So nothing the L2 holds may wait for the engine:
--   a direct store completes when it is in the queue (or goes to the window)
--   a direct load is served only with the queue empty and its last op done;
--     otherwise it is retried, which frees the L2
--   a window load is held until the ARM answers; the ARM NACKs it while the
--     queue is busy, and only then performs the read
-- Assumed, not checked: the window's ring never fills (a full ring does
-- deadlock: the store that finds no slot keeps the L2).  It has 65536 slots, and
-- what must finish before the ARM can drain it is the QD queued stores, a few
-- snooped accesses each; the L2 serves a snoop between two stores.  So the core
-- here takes an access only while there is a slot for it.
-- Each BUG_ knob breaks one of these and must deadlock:
--   BUG_ST_WAIT    a store waits for the queue to drain
--   BUG_FULL_WAIT  a store waits for room in the queue instead of the window
--   BUG_LD_HOLD    a direct load is held until the queue is empty
--   BUG_NO_NACK    the ARM waits for the queue with the load still held
const
  QD: 2;
  WN: 3;
  MAXSNP: 2;
  BUG_ST_WAIT: 0;
  BUG_FULL_WAIT: 0;
  BUG_LD_HOLD: 0;
  BUG_NO_NACK: 0;
type
  core_t: enum {C_NONE, C_ST, C_LD};          -- what the core wants next
  l2_t: enum {L_FREE, L_ST, L_LD, L_WLD};     -- the uncached access the L2 holds
  eng_t: enum {E_IDLE, E_REQ, E_SNP};         -- E_REQ: wants a snoop
  rec_t: enum {R_ST, R_LD, R_DEAD};           -- window records (DEAD: NACKed)
var
  core: core_t;
  l2: l2_t;
  q: 0..QD;                                   -- stores queued
  op: boolean;                                -- a popped store has not taken effect
  eng: eng_t;
  left: 0..MAXSNP;                            -- accesses the walk still makes
  run: boolean;                               -- the channel runs: the device starts accesses too
  w: array [0..WN-1] of rec_t;
  wn: 0..WN;
  held: boolean;                              -- the last record is the held load

function quiet(): boolean;
begin
  return q = 0 & !op;
end;
procedure wpop();
begin
  for i: 0..WN-2 do
    if i + 1 < wn then w[i] := w[i + 1]; else w[i] := R_DEAD; endif;
  endfor;
  w[WN-1] := R_DEAD;
  wn := wn - 1;
end;

-- the core
ruleset c: core_t do
  rule "core issues" core = C_NONE & c != C_NONE ==> core := c; end;
end;
rule "L2 takes it" core != C_NONE & l2 = L_FREE & wn < WN ==>
  if core = C_ST then l2 := L_ST; else l2 := L_LD; endif;
end;

-- the SoC's decode
rule "direct store"
  l2 = L_ST & wn = 0 & q < QD & (BUG_ST_WAIT = 0 | quiet()) ==>
  q := q + 1; l2 := L_FREE; core := C_NONE;
end;
rule "window store"
  l2 = L_ST & wn < WN & BUG_ST_WAIT = 0 & (wn != 0 | (q = QD & BUG_FULL_WAIT = 0)) ==>
  w[wn] := R_ST; wn := wn + 1; l2 := L_FREE; core := C_NONE;
end;
rule "direct load served" l2 = L_LD & wn = 0 & quiet() ==>
  l2 := L_FREE; core := C_NONE;
end;
rule "direct load retried" l2 = L_LD & wn = 0 & !quiet() & BUG_LD_HOLD = 0 ==>
  l2 := L_FREE;                               -- the core still wants it
end;
rule "window load" l2 = L_LD & wn != 0 & wn < WN ==>
  w[wn] := R_LD; wn := wn + 1; held := true; l2 := L_WLD;
end;

-- the ARM, in record order
rule "ARM: store" wn > 0 & w[0] = R_ST & q < QD ==> q := q + 1; wpop(); end;
rule "ARM: NACKed record" wn > 0 & w[0] = R_DEAD ==> wpop(); end;
rule "ARM: load" wn > 0 & w[0] = R_LD & quiet() ==>
  wpop(); held := false; l2 := L_FREE; core := C_NONE;
end;
rule "ARM: NACK" held & !quiet() & BUG_NO_NACK = 0 ==>
  w[wn - 1] := R_DEAD; held := false; l2 := L_FREE;
end;

-- the queue and the engine: an op is taken between accesses
rule "engine takes a store" q > 0 & !op & eng = E_IDLE ==> q := q - 1; op := true; end;
ruleset n: 0..MAXSNP; r: boolean do
  rule "the store takes effect" op & eng = E_IDLE & left = 0 ==>
    run := r;
    left := n;
    if n = 0 then op := false; else eng := E_REQ; endif;
  end;
end;
rule "the device moves data" run & eng = E_IDLE & left = 0 & !op ==> left := 1; eng := E_REQ; end;
rule "snoop taken" eng = E_REQ & l2 = L_FREE ==> eng := E_SNP; end;
rule "access done" eng = E_SNP ==>
  left := left - 1;
  if left = 0 then eng := E_IDLE; op := false; else eng := E_REQ; endif;
end;

startstate
  core := C_NONE; l2 := L_FREE; q := 0; op := false; eng := E_IDLE; left := 0; run := false;
  for i: 0..WN-1 do w[i] := R_DEAD; endfor;
  wn := 0; held := false;
end;

invariant "a held load is the last record"
  held -> (wn > 0 & w[wn - 1] = R_LD & l2 = L_WLD);
-- the L2 can always become free without the engine: what a snoop waits for
invariant "a snoop never waits for an access that waits for the engine"
  (eng = E_REQ & l2 != L_FREE) ->
    ((l2 = L_ST & (q < QD | wn != 0 | (BUG_ST_WAIT = 0 & BUG_FULL_WAIT = 0)) & (BUG_ST_WAIT = 0 | quiet())) |
     (l2 = L_LD & (quiet() | BUG_LD_HOLD = 0 | wn != 0)) |
     (l2 = L_WLD & (quiet() | BUG_NO_NACK = 0)));
