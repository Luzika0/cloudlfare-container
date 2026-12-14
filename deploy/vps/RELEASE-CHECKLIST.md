# Release checklist

Before distributing an installer release, require a green `VPS deployment validation` workflow and run the complete install on each supported host version. The workflow validates syntax, Compose interpolation, and the admin image build; it does not test live DNS propagation, ACME issuance, or real VLESS client traffic.
