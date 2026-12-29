### What's changed in v0.32.0

* feat: Longhorn V2 copy-on-write Postgres branches (#75)

  * feat: Longhorn V2 copy-on-write Postgres branches

  Add opt-in Longhorn storage backend support so PSQLBranch can fork a
  parent database with zero-copy linked clones. Auto mode keeps existing
  EBS snapshot restore, and a live AWS e2e proves independent writes.

  Co-authored-by: Patrick Lee Scott <pat@patscott.io>

  * fix: use TCP password auth in CoW e2e psql checks

  CNPG rejects peer authentication for the app role when psql is invoked
  through kubectl exec. Connect over localhost so the verification queries
  can seed and compare parent and branch data.

  Co-authored-by: Patrick Lee Scott <pat@patscott.io>

  * fix: mark observed PVCs and StorageClasses ready without Ready conditions

  PVC and StorageClass objects do not expose a Ready condition, so
  DeriveFromObject left the CoW branch stuck before snapshotting. Use CEL
  readiness on Bound PVCs and StorageClass provisioners, and treat an
  observed provisioner as sufficient to select linked-clone mode.

  Co-authored-by: Patrick Lee Scott <pat@patscott.io>

  * fix: restore Longhorn CoW branches onto the linked-clone class

  The PSQLBranch XRD defaults branch.storage.class to psql, so linked-clone
  mode kept that class and the recovered CNPG cluster never became Ready.
  Treat the default psql class as unset and use longhorn-v2-linked-clone.

  Co-authored-by: Patrick Lee Scott <pat@patscott.io>

  * fix: wait for CoW clone PVC cleanup after branch delete

  The live e2e proved linked-clone branching, independent writes, and
  unchanged parent data, then failed because the branch PVC was still
  Terminating when the delete check ran. Poll until the clone PVC and
  Longhorn volume are gone, and confirm the parent PVC stays Bound.

  Co-authored-by: Patrick Lee Scott <pat@patscott.io>

  * fix: keep CoW e2e teardown alive and tighten Longhorn defaults

  The latest CoW run never installed Karpenter, hit the 120-minute test
  limit, and then lost AWS credentials before cleanup finished. Refresh
  credentials before teardown, give the job enough time to delete the
  cluster, and stop treating Longhorn V1 classes or schema defaults as
  V2 copy-on-write settings.

  Co-authored-by: Patrick Lee Scott <pat@patscott.io>

  * fix: authenticate Karpenter chart pulls and clean leftover e2e-cow clusters

  The 9d71629 CoW run left the Karpenter Helm release unsynced with no
  Helm state. A matching agent-sandbox-stack failure showed provider-helm
  pulling that chart anonymously from public.ecr.aws and getting HTTP 429.
  Give the CoW e2e Helm provider the existing AWS credentials. The runtime
  config sets the required deployment selector and matching pod labels,
  with those dotted label keys written as KCL dict literals. Dump the
  reconcile error without printing credentials, and delete leftover
  e2e-cow clusters that are not owned by a run still in progress. Retry
  the cluster list for up to two minutes so a just-deleted cluster does
  not fail cleanup.

  Co-authored-by: Patrick Lee Scott <pat@patscott.io>

  * fix: treat an empty managed-resource list as cleanup complete

  The CoW run on 1cd88c6 deleted every managed resource, then cleanup
  kept waiting because kubectl printed "No resources found" and the
  script treated that message as a remaining resource. Stop once the
  managed list is empty so teardown can finish.

  Co-authored-by: Patrick Lee Scott <pat@patscott.io>

  ---------

  Co-authored-by: Cursor Agent <cursoragent@cursor.com>


See full diff: [v0.31.0...v0.32.0](https://github.com/hops-ops/psql-stack/compare/v0.31.0...v0.32.0)
