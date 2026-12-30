/*
 * SSDT-USBX for Redmi Book Pro 15 2023 (Ryzen 7 7840HS / Phoenix).
 *
 * Injects macOS USB power properties via \_SB.USBX on Darwin only,
 * guarded by Apple's device-properties _DSM UUID:
 *   - kUSBSleepPowerSupply / kUSBWakePowerSupply     = 5100 mA (0x13EC)
 *   - kUSBSleepPortCurrentLimit / kUSBWakePortCurrentLimit = 3000 mA (0x0BB8)
 */
DefinitionBlock ("", "SSDT", 2, "RMBP15", "USBX", 0x00002000)
{
    Scope (\_SB)
    {
        Device (USBX)
        {
            Name (_ADR, Zero)  // _ADR: Address

            Method (_STA, 0, NotSerialized)  // _STA: Status
            {
                If (_OSI ("Darwin"))
                {
                    Return (0x0F)
                }

                Return (Zero)
            }

            Method (_DSM, 4, NotSerialized)  // _DSM: Device-Specific Method
            {
                If ((_OSI ("Darwin") == Zero))
                {
                    Return (Buffer (One)
                    {
                         0x00
                    })
                }

                If ((Arg0 != ToUUID ("a0b5b7c6-1318-441c-b0c9-fe695eaf949b")))
                {
                    Return (Buffer (One)
                    {
                         0x00
                    })
                }

                If ((Arg2 == Zero))
                {
                    Return (Buffer (One)
                    {
                         0x03
                    })
                }

                Return (Package (0x08)
                {
                    "kUSBSleepPowerSupply",
                    0x13EC,
                    "kUSBSleepPortCurrentLimit",
                    0x0BB8,
                    "kUSBWakePowerSupply",
                    0x13EC,
                    "kUSBWakePortCurrentLimit",
                    0x0BB8
                })
            }
        }
    }
}
