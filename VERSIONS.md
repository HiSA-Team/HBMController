# Controller versions on the Alveo U280

`AM` is the value of `P_MAPPING_POLICY` in the RTL. The papers number the policies in the opposite order, so the bit layout is given too.

## Brought up

None yet.

## To bring up

| Version | Channels | `P_QUEUE_LEN` | AM | `P_REQ_ID_WIDTH` | Notes |
| ------- | -------- | ------------- | -- | ---------------- | ----- |
| v1 | 1 | 4 | 1 (14R-5C-2BG-2B-PC) | 15 | First bring-up. Same values as the defaults in `hbm_controller.svh`. |
| v2 | 16 | 4 | 1 (14R-5C-2BG-2B-PC) | 15, to be confirmed | 15 bits is the minimum the accelerator needs; timing at 16 channels is not verified. |
