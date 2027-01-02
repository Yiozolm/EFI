/*
 * SSDT-BATT-FULL for Redmi Book Pro 15 2023 (XMCC2209 / Ryzen 7 7840HS).
 *
 * On AC the EC ends the charge a little below the full charge capacity (3741 and
 * 3639 of 3758 mAh seen) and then reports "not charging". SMCBatteryManager sets
 * the FullyCharged flag only when the remaining capacity reaches the full charge
 * capacity, so macOS never saw a full battery. powerd takes "96 % or more, on AC,
 * not full" for a charge about to end and sets a waking alarm every 5 minutes
 * (GaugingMitigationActions): a laptop hibernating on AC with the lid closed was
 * started 75 times in one night (2026-12-31). With the flag set, powerd asks for
 * 60 minutes and no wake.
 *
 * So: on AC, neither charging nor discharging, and at 95 % or more, the remaining
 * capacity is reported as the full one. Everything else is passed through.
 *
 * Requires OpenCore DSDT patch:
 *   Find:    5F 42 53 54 08  (_BST + MethodFlags 0x08, unique in DSDT)
 *   Replace: 58 42 53 54 08  (XBST + MethodFlags 0x08)
 */
DefinitionBlock ("", "SSDT", 2, "RMBP15", "BATTFULL", 0x00001000)
{
    External (_SB_.BATT, DeviceObj)
    External (_SB_.BATT.XBST, MethodObj)    // 0 Arguments
    External (_SB_.PCI0.LPC0.ECOK, MethodObj)    // 0 Arguments
    External (_SB_.PCI0.LPC0.EC0_.ACIN, FieldUnitObj)
    External (_SB_.PCI0.LPC0.EC0_.BTDV, FieldUnitObj)
    External (_SB_.PCI0.LPC0.EC0_.BTFC, FieldUnitObj)
    External (_SB_.PCI0.LPC0.EC0_.ECMT, MutexObj)

    Scope (\_SB.BATT)
    {
        Method (_BST, 0, Serialized)  // _BST: Battery Status
        {
            Local0 = XBST ()
            If (_OSI ("Darwin"))
            {
                // state bits 0..2: discharging, charging, critical; the others (charge limiting) do not matter here
                If ((((ObjectType (Local0) == 0x04) && (SizeOf (Local0) > 0x02)) && ((DerefOf (Local0 [Zero]) & 0x07) == Zero)))
                {
                    If (\_SB.PCI0.LPC0.ECOK ())
                    {
                        If ((Acquire (\_SB.PCI0.LPC0.EC0.ECMT, 0xA000) == Zero))
                        {
                            Local1 = \_SB.PCI0.LPC0.EC0.ACIN
                            // the same sum as BPK1 [0x03] in _BIX, the two must be equal
                            Local2 = ((\_SB.PCI0.LPC0.EC0.BTFC * \_SB.PCI0.LPC0.EC0.BTDV) / 0x03E8)
                            Release (\_SB.PCI0.LPC0.EC0.ECMT)
                            Local3 = DerefOf (Local0 [0x02])
                            If ((((Local1 == One) && (Local3 < Local2)) && ((Local3 * 0x64) >= (Local2 * 0x5F))))
                            {
                                Local0 [0x02] = Local2
                            }
                        }
                    }
                }
            }

            Return (Local0)
        }
    }
}
