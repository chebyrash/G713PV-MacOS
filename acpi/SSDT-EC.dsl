/*
 * ASUS ROG Strix G713PV, BIOS 334: the device named EC that macOS looks for.
 *
 * The firmware's own EC0 reports itself absent (_STA is Zero) and the LPC bridge is called SBRG here. The EFI author's
 * table was scoped to \_SB.PCI0.LPC0, which does not exist on this firmware, so it failed to load.
 */
DefinitionBlock ("", "SSDT", 2, "HACK", "EC", 0x00001000)
{
    External (_SB_.PCI0.SBRG, DeviceObj)

    Scope (\_SB.PCI0.SBRG)
    {
        Device (EC)
        {
            Name (_HID, "ACID0001")
            Method (_STA, 0, NotSerialized)
            {
                If (_OSI ("Darwin"))
                {
                    Return (0x0F)
                }

                Return (Zero)
            }
        }
    }
}
