-- f2_doorbell.m -- host-staged data + doorbell ordering through f2/design/f2_ddr_mux.sv
--
-- Question: on AWS F2 the host stages data in card DDR through BAR4 (PCIS, posted,
-- write-combining) and then rings a doorbell; the RTL consumer (master 1 of the mux)
-- then reads the data.  Which host protocol guarantees that the consumer reads the
-- NEW data?
--
-- The mux (master 0 = PCIS host, master 1 = core/engine, one DDR port) is transcribed
-- rule-for-rule from f2_ddr_mux.sv: the write FSM W_IDLE/W_DATA/W_RESP with its
-- own/lock/last arbitration, and the read channel's rd_busy/own/lock/last.  One clock
-- of the IDLE logic is one rule firing; the slave's ready is a free choice per cycle.
--
-- Environment (the assumptions, stated here and nowhere else):
--   A1 x86: the data lines leave the core in ANY order (write-combining eviction);
--      an mfence orders everything before it ahead of everything after it.
--   A2 PCIe + shell bridge: PCIS writes reach the mux's s0 AW in the order they left
--      the core (posted writes are ordered on the link; the bridge is assumed in
--      order).  The bridge's AR channel is independent: a host read may be offered at
--      s0 AR while earlier writes still wait at s0 AW.
--   A3 DDR controller: a write is applied to memory at some point before its B (AXI:
--      B means observable).  A read samples memory at any point between its AR
--      handshake and its R.
--   One beat per burst (wlast on the first W) -- the W_DATA multi-beat loop does not
--   change ordering.
--
-- HOST_MODE:
--   0  data; mfence; marker (own line); mfence; read the marker until it is NEW; doorbell
--   1  data; mfence; read the last data line (program order) until it is NEW; doorbell
--   2  data; mfence; read the last data line once (any value); doorbell
-- Expected: 0 holds; 1 and 2 have counterexamples (consumer reads stale data).

const
  HOST_MODE: 0;
  S1_RAND_WRITES: 2;     -- contending core writes to an unrelated line
  S1_RAND_READS: 2;      -- contending core reads of it

type
  addr_t: enum { D0, D1, MK, XL };   -- two data lines, the marker, an unrelated line
  wst_t: enum { W_IDLE, W_DATA, W_RESP };
  hst_t: enum { H_STAGE, H_MARK, H_POLL, H_WAIT, H_RANG };
  est_t: enum { E_IDLE, E_RD0, E_WAIT0, E_RD1, E_WAIT1, E_DONE };
  qidx_t: 0..3;

var
  mem: array [addr_t] of boolean;    -- false = old contents, true = the new data

  -- mux write channel (f2_ddr_mux.sv r_wr_*)
  wr_state: wst_t;
  wr_own, wr_lock, wr_last: boolean; -- own/last: true = master 1
  wr_addr: addr_t;
  wr_applied: boolean;               -- the slave applied the write (B may follow)

  -- mux read channel (r_rd_*)
  rd_busy, rd_own, rd_lock, rd_last: boolean;
  rd_addr: addr_t;
  rd_sampled, rd_val: boolean;

  -- master 0: the PCIS bridge's AW queue (in order, A2) and its one AR slot
  s0q: array [0..2] of addr_t;
  s0n: qidx_t;
  s0ar_valid: boolean;
  s0ar_addr: addr_t;

  -- master 1: one AW slot (random writes) and one AR slot (engine or random)
  s1aw_valid: boolean;
  s1ar_valid, s1ar_engine: boolean;
  s1ar_addr: addr_t;
  s1_wn, s1_rn: 0..2;

  -- host
  hst: hst_t;
  d0_issued, d1_issued: boolean;
  doorbell: boolean;

  -- consumer engine
  est: est_t;
  bad: boolean;                      -- the consumer read stale data

procedure s0_push(a: addr_t);
begin
  assert s0n < 3 "s0 queue overflow";
  s0q[s0n] := a;
  s0n := s0n + 1;
end;

procedure s0_pop();
begin
  for i: 0..1 do
    s0q[i] := s0q[i + 1];
  end;
  s0n := s0n - 1;
end;

function poll_addr(): addr_t;
begin
  if HOST_MODE = 0 then
    return MK;
  else
    return D1;
  end;
end;

-- ---- the host ----

rule "host stages D0 (any order: WC)"
  hst = H_STAGE & !d0_issued
==>
  s0_push(D0);
  d0_issued := true;
end;

rule "host stages D1 (any order: WC)"
  hst = H_STAGE & !d1_issued
==>
  s0_push(D1);
  d1_issued := true;
end;

rule "host: mfence, then the marker or the poll"
  hst = H_STAGE & d0_issued & d1_issued
==>
  if HOST_MODE = 0 then
    hst := H_MARK;
  else
    hst := H_POLL;
  end;
end;

rule "host writes the marker (after mfence)"
  hst = H_MARK
==>
  s0_push(MK);
  hst := H_POLL;     -- second mfence: the poll read comes after the marker
end;

rule "host offers its poll read at s0 AR"
  hst = H_POLL & !s0ar_valid
==>
  s0ar_valid := true;
  s0ar_addr := poll_addr();
  hst := H_WAIT;
end;

-- ---- master 1: the consumer engine and random contention ----

rule "engine sees the doorbell"
  est = E_IDLE & doorbell
==>
  est := E_RD0;
end;

rule "engine offers AR D0"
  est = E_RD0 & !s1ar_valid
==>
  s1ar_valid := true;
  s1ar_engine := true;
  s1ar_addr := D0;
  est := E_WAIT0;
end;

rule "engine offers AR D1"
  est = E_RD1 & !s1ar_valid
==>
  s1ar_valid := true;
  s1ar_engine := true;
  s1ar_addr := D1;
  est := E_WAIT1;
end;

rule "core: random write to XL"
  !s1aw_valid & s1_wn < S1_RAND_WRITES
==>
  s1aw_valid := true;
  s1_wn := s1_wn + 1;
end;

rule "core: random read of XL"
  !s1ar_valid & s1_rn < S1_RAND_READS
==>
  s1ar_valid := true;
  s1ar_engine := false;
  s1ar_addr := XL;
  s1_rn := s1_rn + 1;
end;

-- ---- f2_ddr_mux write channel ----

ruleset m_awready: boolean do
rule "mux W_IDLE cycle"
  wr_state = W_IDLE
==>
var sel, s0v, s1v, mv: boolean;
begin
  s0v := s0n > 0;
  s1v := s1aw_valid;
  -- t_wr_sel = r_wr_lock ? r_wr_own : (s0_awvalid & s1_awvalid) ? ~r_wr_last : s1_awvalid
  if wr_lock then
    sel := wr_own;
  elsif s0v & s1v then
    sel := !wr_last;
  else
    sel := s1v;
  end;
  if sel then
    mv := s1v;
  else
    mv := s0v;
  end;
  wr_own := sel;
  wr_lock := mv & !m_awready;
  if mv & m_awready then
    wr_state := W_DATA;
    wr_last := sel;
    if sel then
      wr_addr := XL;
      s1aw_valid := false;
    else
      wr_addr := s0q[0];
      s0_pop();
    end;
  end;
end;
end;

rule "mux W_DATA: the last beat is taken"
  wr_state = W_DATA
==>
  wr_state := W_RESP;
  wr_applied := false;
end;

rule "DDR applies the write (before its B, A3)"
  wr_state = W_RESP & !wr_applied
==>
  if wr_addr != XL then
    mem[wr_addr] := true;
  end;
  wr_applied := true;
end;

rule "mux W_RESP: B to its owner"
  wr_state = W_RESP & wr_applied
==>
  wr_state := W_IDLE;
end;

-- ---- f2_ddr_mux read channel ----

ruleset m_arready: boolean do
rule "mux read idle cycle"
  !rd_busy
==>
var sel, s0v, s1v, mv: boolean;
begin
  s0v := s0ar_valid;
  s1v := s1ar_valid;
  if rd_lock then
    sel := rd_own;
  elsif s0v & s1v then
    sel := !rd_last;
  else
    sel := s1v;
  end;
  if sel then
    mv := s1v;
  else
    mv := s0v;
  end;
  rd_own := sel;
  rd_lock := mv & !m_arready;
  if mv & m_arready then
    rd_busy := true;
    rd_last := sel;
    rd_sampled := false;
    if sel then
      rd_addr := s1ar_addr;
    else
      rd_addr := s0ar_addr;
    end;
  end;
end;
end;

rule "DDR samples the read (any time before R, A3)"
  rd_busy & !rd_sampled
==>
  rd_val := mem[rd_addr];
  rd_sampled := true;
end;

rule "mux R (rlast) to its owner"
  rd_busy & rd_sampled
==>
  rd_busy := false;
  if rd_own then
    -- master 1
    s1ar_valid := false;
    if s1ar_engine then
      if !rd_val then
        bad := true;
      end;
      if est = E_WAIT0 then
        est := E_RD1;
      elsif est = E_WAIT1 then
        est := E_DONE;
      end;
    end;
  else
    -- master 0: the host's poll
    s0ar_valid := false;
    if HOST_MODE = 2 | rd_val then
      hst := H_RANG;
      doorbell := true;
    else
      hst := H_POLL;
    end;
  end;
end;

startstate
begin
  for a: addr_t do
    mem[a] := false;
  end;
  wr_state := W_IDLE;
  wr_own := false;
  wr_lock := false;
  wr_last := false;
  wr_addr := XL;
  wr_applied := false;
  rd_busy := false;
  rd_own := false;
  rd_lock := false;
  rd_last := false;
  rd_addr := XL;
  rd_sampled := false;
  rd_val := false;
  for i: 0..2 do
    s0q[i] := XL;
  end;
  s0n := 0;
  s0ar_valid := false;
  s0ar_addr := XL;
  s1aw_valid := false;
  s1ar_valid := false;
  s1ar_engine := false;
  s1ar_addr := XL;
  s1_wn := 0;
  s1_rn := 0;
  hst := H_STAGE;
  d0_issued := false;
  d1_issued := false;
  doorbell := false;
  est := E_IDLE;
  bad := false;
end;

invariant "the consumer never reads stale staged data"
  !bad;

-- no hang: from every reachable state the consumer can still finish (run with
-- --deadlock-detection off; the finished, idle state stutters by design)
liveness "the consumer finishes"
  est = E_DONE;
