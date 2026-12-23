#!/usr/bin/env python3
"""Emit kansas_soc.sv: core_l1d_l1i's ports passed through under their own names
(but its memory bus), plus the Mac SoC's memory lanes and ARM window."""
import re, sys
src = open(sys.argv[1]).read()
mod = src[src.index('module core_l1d_l1i'):]
hdr = mod[:mod.index(');')]
body = mod[mod.index(');'):mod.index('endmodule')]
# port names in header order, with the VERILATOR ifdef kept
names = []
for tok in re.findall(r'`ifdef VERILATOR|`endif|[A-Za-z_][A-Za-z0-9_]*', hdr.split('(', 1)[1]):
    names.append(tok)
MEM = {'mem_req_valid', 'mem_req_addr', 'mem_req_store_data', 'mem_req_opcode', 'mem_req_mask',
       'mem_req_uncached', 'mem_rsp_valid', 'mem_rsp_bad', 'mem_rsp_retry', 'mem_rsp_load_data'}
# the L2's DMA window comes from dma_snoop_shim: not ports of the SoC
INNER = {'dma_win_valid', 'dma_win_addr'}
decl = {}
for m in re.finditer(r'^\s*((?:input|output)\s+logic\b[^;]*?)\b([A-Za-z_][A-Za-z0-9_]*)\s*;', body, re.M):
    decl[m.group(2)] = re.sub(r'\s+', ' ', m.group(1)).strip()
out = []
plist = []
for n in names:
    if n.startswith('`'):
        plist.append(n)
    elif n not in MEM and n not in INNER:
        plist.append(n)
NEW = ['mem_req_valid', 'mem_req_addr', 'mem_req_store_data', 'mem_req_opcode', 'mem_req_mask',
       'mem_rsp_valid', 'mem_rsp_load_data',
       'mem2_req_valid', 'mem2_req_addr', 'mem2_req_opcode', 'mem2_req_store_data', 'mem2_req_mask',
       'mem2_rsp_valid',
       'win_cons', 'win_ans_lo', 'win_ans_hi', 'win_ans_seq', 'win_prod', 'win_drained', 'win_pend',
       'win_pend_seq', 'vram_base',
       'dma_cmd_data', 'dma_cmd', 'dma_stat0', 'dma_stat1', 'dma_stat2', 'dma_stat3', 'dma_stat4', 'dma_stat5',
       'scsi_ctl', 'scsi_ans', 'scsi_req', 'scsi_ack', 'scsi_ack_data',
       'gc_base', 'gc_cmd_data', 'gc_cmd', 'gc_events', 'gc_mask', 'gc_levels', 'snd_status',
       '`ifdef VERILATOR', 'mem_req_dma', 'dev_cpu_done', 'dev_cpu_store', 'dev_cpu_addr', 'dev_cpu_mask', 'dev_cpu_rdata', 'dev_cpu_retries', '`endif', 'vram_wide']
# the core's snoop port is behind snoop_arb, its interrupt behind gc_intc
OWN = {'snoop_req_valid', 'snoop_req_addr', 'snoop_req_ack', 'snoop_req_wbinv', 'snoop_done', 'ext_irq'}
print(open(sys.argv[2]).read().split('//@@PORTS@@')[0], end='')
lines = []
for p in plist + NEW:
    lines.append(p if p.startswith('`') else '\t\t' + p + ',')
# drop the comma after the last real port
for i in range(len(lines) - 1, -1, -1):
    if not lines[i].startswith('`'):
        lines[i] = lines[i].rstrip(',')
        break
print('\n'.join(lines))
print('\t\t);')
print('   /* ---- core_l1d_l1i\'s ports, passed through (but its memory bus) ---- */')
inif = False
for p in plist:
    if p == '`ifdef VERILATOR':
        print('`ifdef VERILATOR'); continue
    if p == '`endif':
        print('`endif'); continue
    print('   %s %s;' % (decl[p], p))
rest = open(sys.argv[2]).read().split('//@@PORTS@@')[1]
inst = []
for p in plist:
    if p.startswith('`'):
        inst.append(p)
    else:
        inst.append('\t\t.%s(%s),' % (p, ('c_' + p) if p in OWN else p))
for p, w in (('mem_req_valid', 'c_req_valid'), ('mem_req_addr', 'c_req_addr'),
             ('mem_req_store_data', 'c_req_store_data'), ('mem_req_opcode', 'c_req_opcode'),
             ('mem_req_mask', 'c_req_mask'), ('mem_req_uncached', 'c_req_uncached'),
             ('mem_rsp_valid', 'c_rsp_valid'), ('mem_rsp_bad', "1'b0"), ('mem_rsp_retry', 'c_rsp_retry'),
             ('mem_rsp_load_data', 'c_rsp_load_data'),
             ('dma_win_valid', 'w_dma_win_valid'), ('dma_win_addr', 'w_dma_win_addr')):
    inst.append('\t\t.%s(%s),' % (p, w))
inst[-1] = inst[-1].rstrip(',')
print(rest.replace('//@@INST@@', '\n'.join(inst)), end='')
