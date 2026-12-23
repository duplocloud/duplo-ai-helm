# Privacy

DuploCloud's privacy policy is at **<https://duplocloud.com/legal/privacy-policy/>**.

What this chart deploys sends to DuploCloud:

- **License checks.** The backend and the installer contact the license server selected by `licensing.console`
  (`https://console.duplocloud.com` by default) to validate the license token.
- **The analytics collector**, only if you turn it on (`collector.enabled`, off by default). It reports to
  `collector.controlPlaneUrl`.
- **Product usage metrics** from the web UI, only if a user opts in inside the product.

Questions: **ai-reporting@duplocloud.net**.
