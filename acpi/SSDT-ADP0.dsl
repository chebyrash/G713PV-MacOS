/*
 * ASUS ROG Strix G713PV, BIOS 334: charger state for macOS.
 *
 * The firmware's ADP0._PSR (renamed to XPSR by an ACPI patch in config.plist) also calls AFN4 and ALIB, which is what
 * the rename avoids. The charger state itself comes from SACM, which reads memory-mapped EC fields and takes no mutex in
 * this firmware. The EFI author's version acquired \_SB.PCI0.SBRG.MUEX, which BIOS 334 does not have, so every _PSR
 * call failed with AE_NOT_FOUND and macOS reported battery power.
 */
DefinitionBlock ("", "SSDT", 2, "HACK", "ADP0FIX", 0x00000001)
{
    External (_SB_.PCI0.SBRG.ADP0, DeviceObj)
    External (_SB_.PCI0.SBRG.ADP0.XPSR, MethodObj)
    External (_SB_.PCI0.SBRG.ECOK, IntObj)
    External (_SB_.PCI0.SBRG.SACM, MethodObj)

    Scope (_SB.PCI0.SBRG.ADP0)
    {
        Method (_PSR, 0, NotSerialized)
        {
            If (_OSI ("Darwin"))
            {
                If (\_SB.PCI0.SBRG.ECOK)
                {
                    Return (\_SB.PCI0.SBRG.SACM ())
                }

                Return (One)
            }

            Return (XPSR ())
        }
    }
}
