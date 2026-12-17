# ``RpmsgReader``

Read rights-protected Outlook messages: who protected them, when, and with which rights template.

## Overview

A message protected with Information Rights Management arrives as a message.rpmsg attachment ([MS-OXORMMS](https://learn.microsoft.com/en-us/openspecs/exchange_server_protocols/ms-oxormms/)). The message is encrypted, but its publishing licence isn't. ``RpmsgFile`` decompresses the file and reads the licence, and ``RightsLicense`` gives the licence's owner, issue time, template and licensing servers.

```swift
let file = try RpmsgFile(data: attachmentData)
if let license = file.license {
    print(license.owner ?? "", license.templateDescription()?.name ?? "", license.issuedTime ?? .distantPast)
}
```

An Outlook message's `PidNameRightsManagementLicense` property holds the same licence, which ``RightsLicense/init(rightsManagementLicense:)`` reads.

## Topics

### Reading files

- ``RpmsgFile``
- ``RpmsgError``

### Licences

- ``RightsLicense``
- ``RightsTemplateDescription``
- ``RightsPrincipal``
- ``RightsDistributionPoint``
- ``XrMLElement``
