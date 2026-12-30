/*
 * SSDT-BATT-BIX for Redmi Book Pro 15 2023 (XMCC2209 / Ryzen 7 7840HS).
 *
 * OEM \_SB.BATT._BIX hardcodes BPK1[0x08] (Cycle Count) to Zero, even though
 * EC0.ERAM (SystemMemory @ 0xFE0B0300) exposes the 16-bit BTCC field alongside
 * BTDC / BTFC / BTDV / BTVT.
 *
 * Requires OpenCore DSDT patch:
 *   Find:    5F 42 49 58 00  (_BIX + MethodFlags 0x00, unique in DSDT)
 *   Replace: 58 42 49 58 00  (XBIX + MethodFlags 0x00)
 */
DefinitionBlock ("", "SSDT", 2, "RMBP15", "BATTBIX", 0x00001000)
{
    External (_SB_.BATT, DeviceObj)
    External (_SB_.BATT.XBIX, MethodObj)    // 0 Arguments
    External (_SB_.PCI0.LPC0.ECOK, MethodObj)    // 0 Arguments
    External (_SB_.PCI0.LPC0.EC0_.BTCC, FieldUnitObj)
    External (_SB_.PCI0.LPC0.EC0_.ECMT, MutexObj)

    Scope (\_SB.BATT)
    {
        Method (_BIX, 0, NotSerialized)  // _BIX: Battery Information Extended
        {
            Local0 = XBIX ()
            If (_OSI ("Darwin"))
            {
                If ((ObjectType (Local0) == 0x04))
                {
                    If ((SizeOf (Local0) > 0x08))
                    {
                        If (\_SB.PCI0.LPC0.ECOK ())
                        {
                            If ((Acquire (\_SB.PCI0.LPC0.EC0.ECMT, 0xA000) == Zero))
                            {
                                Local1 = \_SB.PCI0.LPC0.EC0.BTCC
                                Release (\_SB.PCI0.LPC0.EC0.ECMT)
                                If ((Local1 != 0xFFFF))
                                {
                                    Local0 [0x08] = Local1
                                }
                            }
                        }
                    }
                }
            }

            Return (Local0)
        }
    }
}
