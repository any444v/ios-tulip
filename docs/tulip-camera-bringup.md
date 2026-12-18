# Tulip Camera Bring-up (S5K2L7 + S5K3T1)

## Fixes
1. boot-arg lv_isp_platform=0xc0 (1442 switched default to 0xa0, blocking mediaserverd sel 58).
2. Commented out adapt_lavender_for_tulip.py in .github/workflows/xnu-tulip-mixed.yml (was wiping 1455..1476 and 2004-tulip-camera.patch).
3. Updated init table offset in 2004-tulip-camera.patch from 0x9f58 (init[0] sw-reset) to 0xfd28 (init[1]: 94 entries S5K2L7, 581 entries S5K3T1).

## Verified
- S5K2L7 streaming 2016x1512 -> 1504x1128 420f in 14 ms, 0 table errors, 0 overflow, live preview in Camera.app.

## Next
- Adapt 1421 autofocus for AK7374 (libactuator_tulip_s5k2l7_ofilm_i_ak7374.so) instead of lavender DW9800.
- Verify S5K2L7 Bayer order/AWB and S5K3T1 front camera.
