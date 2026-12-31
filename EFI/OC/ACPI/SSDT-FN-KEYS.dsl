/*
 * SSDT-FN-KEYS for Redmi Book Pro 15 2023 (XMCC2209 / Ryzen 7 7840HS).
 *
 * 1) Restores Fn+K hardware performance mode cycling (Quiet / Balanced / Turbo):
 *    OEM \_SB.PCI0.LPC0.EC0._Q24 calls WMID.QV20(0x16), sleeps 500 ms waiting
 *    for a Windows WMI listener to invoke WMID._WED(0x20) -> WMID.EV20()
 *    (which rotates EC0.STNM: 1 Balanced -> 3 Turbo -> 2 Quiet -> 1), then
 *    calls HPTC(STNM) -> ALIB(0x0C) to push AMD Phoenix SMU power limits.
 *    Because macOS has no WMI listener for PNP0C14/MIFS, EC0.STNM never rotates.
 *    Under Darwin, invoke WMID.EV20() synchronously before HPTC(STNM); on
 *    non-Darwin OSes, delegate unchanged to XQ24().
 *
 * 2) Fixes OEM BIOS off-by-one bug in \_SB.PCI0.LPC0.EC0.SVRP:
 *    OEM SVRP allocates Buffer(0x12) and packs 3 records (2 + 3*5 = 17 = 0x11
 *    bytes), but sets SSZE = 0x12 instead of 0x11. \_SB.A032's loop runs a 4th
 *    iteration at index 0x11 and reads Arg0[0x12] out of bounds, logging
 *    AE_AML_BUFFER_LIMIT on boot, AC adapter events, and Fn+K presses.
 *    Under Darwin, pack an exact 0x11-byte buffer (matching OEM SAPL) with
 *    SSZE = 0x11; on non-Darwin OSes, delegate unchanged to XVRP().
 *
 * Requires OpenCore DSDT patches (both unique in DSDT, Count=1):
 *   1. _Q24 -> XQ24:
 *        Find:    5F 51 32 34 00     (_Q24 + MethodFlags 0x00)
 *        Replace: 58 51 32 34 00     (XQ24 + MethodFlags 0x00)
 *   2. SVRP -> XVRP:
 *        Find:    53 56 52 50 0B A0  (SVRP + MethodFlags 0x0B + IfOp 0xA0)
 *        Replace: 58 56 52 50 0B A0  (XVRP + MethodFlags 0x0B + IfOp 0xA0)
 */
DefinitionBlock ("", "SSDT", 2, "RMBP15", "FNKEYS", 0x00001001)
{
    External (DPTC, FieldUnitObj)
    External (_SB_.ALIB, MethodObj)                   // 2 Arguments
    External (_SB_.PCI0.LPC0.EC0_, DeviceObj)
    External (_SB_.PCI0.LPC0.EC0_.D8XH, MethodObj)    // 2 Arguments
    External (_SB_.PCI0.LPC0.EC0_.HPTC, MethodObj)    // 1 Arguments
    External (_SB_.PCI0.LPC0.EC0_.STNM, FieldUnitObj)
    External (_SB_.PCI0.LPC0.EC0_.XQ24, MethodObj)    // 0 Arguments
    External (_SB_.PCI0.LPC0.EC0_.XVRP, MethodObj)    // 3 Arguments
    External (_SB_.PCI0.WMID.EV20, MethodObj)         // 0 Arguments
    External (_SB_.PCI0.WMID.QV20, MethodObj)         // 1 Arguments

    Scope (\_SB.PCI0.LPC0.EC0)
    {
        Method (_Q24, 0, NotSerialized)  // _Qxx: EC Query, xx=0x00-0xFF
        {
            If (_OSI ("Darwin"))
            {
                D8XH (Zero, 0x24)
                If (CondRefOf (\_SB.PCI0.WMID.QV20))
                {
                    \_SB.PCI0.WMID.QV20 (0x16)
                }

                If (CondRefOf (\_SB.PCI0.WMID.EV20))
                {
                    \_SB.PCI0.WMID.EV20 ()
                }

                Sleep (0x14)
                HPTC (STNM)
            }
            Else
            {
                XQ24 ()
            }
        }

        Method (SVRP, 3, Serialized)
        {
            If (_OSI ("Darwin"))
            {
                If ((\DPTC == One))
                {
                    Local0 = Buffer (0x11){}
                    CreateWordField (Local0, Zero, SSZE)
                    CreateByteField (Local0, 0x02, PMDH)
                    CreateDWordField (Local0, 0x03, VCLT)
                    CreateByteField (Local0, 0x07, PMDI)
                    CreateDWordField (Local0, 0x08, VMCL)
                    CreateByteField (Local0, 0x0C, PMDB)
                    CreateDWordField (Local0, 0x0D, P3TL)
                    SSZE = 0x11
                    PMDH = 0x0B
                    VCLT = Arg0
                    PMDI = 0x0C
                    VMCL = Arg1
                    PMDB = 0x32
                    P3TL = Arg2
                    \_SB.ALIB (0x0C, Local0)
                }
            }
            Else
            {
                XVRP (Arg0, Arg1, Arg2)
            }
        }
    }
}
