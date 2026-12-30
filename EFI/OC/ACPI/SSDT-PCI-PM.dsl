/*
 * SSDT-PCI-PM for Redmi Book Pro 15 2023 (Ryzen 7 7840HS / Phoenix).
 *
 * Audited against all 28 dumped OEM ACPI tables (DSDT + SSDT-1..27) and live
 * IOACPIPlane so every Scope target exists in DSDT and has ZERO collisions:
 *
 *   1. No OEM _STA and no OEM _DSM -> Darwin-only _STA=0 + _DSM (#disabled):
 *      - \_SB.PCI0.GPP7.DEV0 : Realtek RTS525A SD Card Reader (10ec:525a)
 *      - \_SB.PCI0.GP17.MP2C : AMD Sensor Fusion Hub MP2 (1022:164a)
 *
 *   2. OEM SSDT-21/22 defines _STA, NO OEM _DSM anywhere -> Darwin-only _DSM (#disabled):
 *      - \_SB.PCI0.GP17.XHC1 : Unused 0-port USB controller (1022:15ba; stops AppleUSBXHCIPCI 100% ON)
 *      - \_SB.PCI0.GP19.XHC4 : Unused 0-port USB controller (1022:15c1; stops AppleUSBXHCIPCI 100% ON)
 *      - \_SB.PCI0.GP17.HDAU : AMD HDMI/DP Audio (1002:1640, no audio driver)
 *      - \_SB.PCI0.GP17.ACP  : AMD Audio CoProcessor DSP (1022:15e2, unused on macOS)
 *
 * Note: GP17.AZAL is NOT defined in DSDT (only referenced externally in OEM SSDT-22),
 * so it is intentionally omitted here to prevent AE_NOT_FOUND table load failure.
 *
 * Windows / Linux receive standard empty _DSM (0x00) and _STA (0x0F).
 */
DefinitionBlock ("", "SSDT", 2, "RMBP15", "PCIPM", 0x00003000)
{
    External (_SB_.PCI0.GPP7.DEV0, DeviceObj)
    External (_SB_.PCI0.GP17.MP2C, DeviceObj)
    External (_SB_.PCI0.GP17.XHC1, DeviceObj)
    External (_SB_.PCI0.GP19.XHC4, DeviceObj)
    External (_SB_.PCI0.GP17.HDAU, DeviceObj)
    External (_SB_.PCI0.GP17.ACP, DeviceObj)

    Method (XPMD, 2, NotSerialized)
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

        If ((Arg1 == Zero))
        {
            Return (Buffer (One)
            {
                 0x03
            })
        }

        Return (Package (0x0A)
        {
            "name",
            Buffer (0x0A)
            {
                "#disabled"
            },

            "IOName",
            "#disabled",
            "class-code",
            Buffer (0x04)
            {
                 0xFF, 0xFF, 0xFF, 0xFF
            },

            "vendor-id",
            Buffer (0x04)
            {
                 0xFF, 0xFF, 0x00, 0x00
            },

            "device-id",
            Buffer (0x04)
            {
                 0xFF, 0xFF, 0x00, 0x00
            }
        })
    }

    Scope (\_SB.PCI0.GPP7.DEV0)
    {
        Method (_STA, 0, NotSerialized)
        {
            If (_OSI ("Darwin"))
            {
                Return (Zero)
            }

            Return (0x0F)
        }

        Method (_DSM, 4, NotSerialized)
        {
            Return (\XPMD (Arg0, Arg2))
        }
    }

    Scope (\_SB.PCI0.GP17.MP2C)
    {
        Method (_STA, 0, NotSerialized)
        {
            If (_OSI ("Darwin"))
            {
                Return (Zero)
            }

            Return (0x0F)
        }

        Method (_DSM, 4, NotSerialized)
        {
            Return (\XPMD (Arg0, Arg2))
        }
    }

    Scope (\_SB.PCI0.GP17.XHC1)
    {
        Method (_DSM, 4, NotSerialized)
        {
            Return (\XPMD (Arg0, Arg2))
        }
    }

    Scope (\_SB.PCI0.GP19.XHC4)
    {
        Method (_DSM, 4, NotSerialized)
        {
            Return (\XPMD (Arg0, Arg2))
        }
    }

    Scope (\_SB.PCI0.GP17.HDAU)
    {
        Method (_DSM, 4, NotSerialized)
        {
            Return (\XPMD (Arg0, Arg2))
        }
    }

    Scope (\_SB.PCI0.GP17.ACP)
    {
        Method (_DSM, 4, NotSerialized)
        {
            Return (\XPMD (Arg0, Arg2))
        }
    }
}
