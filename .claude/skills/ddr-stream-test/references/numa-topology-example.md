# NUMA Topology Example

This example is based on the current target topology provided by the user.

## Node to CPU mapping

- node 0: `0 1 2 3 4 5 6 7 16 17 18 19 20 21 22 23 32 33 34 35`
  - affinity: `0-7,16-23,32-35`
  - threads: `20`
- node 1: `8 9 10 11 12 13 14 15 24 25 26 27 28 29 30 31 44 45 46 47`
  - affinity: `8-15,24-31,44-47`
  - threads: `20`
- node 2: `36 37 38 39 48 49 50 51 52 53 54 55 64 65 66 67 68 69 70 71`
  - affinity: `36-39,48-55,64-71`
  - threads: `20`
- node 3: `40 41 42 43 56 57 58 59 60 61 62 63 72 73 74 75 76 77 78 79`
  - affinity: `40-43,56-63,72-79`
  - threads: `20`
- node 4: `80 81 82 83 84 85 86 87 96 97 98 99 100 101 102 103 112 113 114 115`
  - affinity: `80-87,96-103,112-115`
  - threads: `20`
- node 5: `88 89 90 91 92 93 94 95 104 105 106 107 108 109 110 111 124 125 126 127`
  - affinity: `88-95,104-111,124-127`
  - threads: `20`
- node 6: `116 117 118 119 128 129 130 131 132 133 134 135 144 145 146 147 148 149 150 151`
  - affinity: `116-119,128-135,144-151`
  - threads: `20`
- node 7: `120 121 122 123 136 137 138 139 140 141 142 143 152 153 154 155 156 157 158 159`
  - affinity: `120-123,136-143,152-159`
  - threads: `20`

## Usage rule

When generating a benchmark round for a node:
- use the node's affinity string as `GOMP_CPU_AFFINITY`
- set `OMP_NUM_THREADS` to the affinity core count
- keep the core list order stable unless the user asks for a different layout
