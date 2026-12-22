# Canonical Mix artifacts

Development packaging rules for source builds. Use sibling path dependencies while testing. Archive and registry checks are separate from live guest execution.

The source Mix application name is the release identity. One versioned package
owns each library application and its private assets. Publish the selected
dependency closure in dependency order. Never merge modules or change the app
at the other end of an edge. Workspaces, integration projects and build scripts
are private. See [composition](../guides/composition_and_packaging.md).
