# Power11 lab hardware state, 2026-11-10

Captured before the four 1-core LPARs (vm05-vm08) are released back to IBM. Every Stage 1 and
Stage 2 measurement in the 2026-11 campaign ran on this hardware; once the small LPARs are gone
those datasets are frozen and this file is the only record of what produced them.

| host | ip | role | cores | SMT | RAM | NVMe | drive | firmware | PCIe link |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| vm01 | 129.40.56.124 | server | 8 | 8 | 61G | 1 | 800GB NVMe Gen4 U.2 Slim SSD (800 GB) | REV.SN56 | Speed 16GT/s Width x4 |
| vm02 | 129.40.56.120 | server | 8 | 8 | 61G | 1 | 800GB NVMe Gen4 U.2 Slim SSD (800 GB) | REV.SN56 | Speed 16GT/s Width x4 |
| vm03 | 129.40.56.115 | generator | 8 | 8 | 61G | 1 | 800GB NVMe Gen4 U.2 Slim SSD (800 GB) | REV.SN56 | Speed 16GT/s Width x4 |
| vm05 | 129.40.56.116 | server-small | 1 | 8 | 14G | 1 | 800GB NVMe Gen4 U.2 Slim SSD (800 GB) | REV.SN56 | Speed 16GT/s Width x4 |
| vm06 | 129.40.56.117 | server-small | 1 | 8 | 14G | 1 | 800GB NVMe Gen4 U.2 Slim SSD (800 GB) | REV.SN56 | Speed 16GT/s Width x4 |
| vm07 | 129.40.56.118 | server-small | 1 | 8 | 14G | 1 | 800GB NVMe Gen4 U.2 Slim SSD (800 GB) | REV.SN56 | Speed 16GT/s Width x4 |
| vm08 | 129.40.56.119 | server-small | 1 | 8 | 14G | 1 | 800GB NVMe Gen4 U.2 Slim SSD (800 GB) | REV.SN56 | Speed 16GT/s Width x4 |

## Frame and OS
- Model: IBM,9080-HEU
- Serial: IBM,0278CDB08
- OS: Red Hat Enterprise Linux release 9.8 (Plow), kernel 5.14.0-687.5.3.el9_8.ppc64le, ppc64le
- GridGain: 8.9.33, IBM Semeru (OpenJ9) 17
- Licence at capture time: max-cpus 64, grace-burst 120 min, expires 09/12/27

## Notes that matter for reading the frozen data

- Every machine has exactly ONE NVMe, the same 800 GB model, on a full Gen4 x4 link.
  The large LPARs therefore carry 8x the cores of a small one behind identical storage.
- Each GridGain node was pinned with systemd `CPUAffinity`; at SMT8, 8 logical CPUs = 1 core.
- vm04 (129.40.56.113) is an x86_64 KVM box running Prometheus and Kafka; it is not an LPAR
  and is not part of the measured estate.
