import base64
import file
import datetime
import math
import models.io.upbound.dev.meta.v1alpha1 as metav1alpha1

# ==============================================================================
# AWS e2e for Longhorn V2 copy-on-write PSQLBranch.
#
# Brings up hops-ops/aws-eks-cluster with storageNvme, volume-snapshot-stack,
# cert-stack, longhorn-stack, PSQLStack (storageBackend=longhorn), and a parent
# PSQLCluster. skipDelete leaves the control plane up so the workflow can seed
# parent data, create a branch, and prove independent writes.
# ==============================================================================

_creds = file.read("secrets/aws-creds")
_base64_creds = base64.encode(_creds)
_aws_access_key_id = [line.split("=", 1)[1].strip() for line in _creds.split("\n") if line.strip().startswith("aws_access_key_id")][0]
_aws_secret_access_key = [line.split("=", 1)[1].strip() for line in _creds.split("\n") if line.strip().startswith("aws_secret_access_key")][0]
_aws_session_token = [line.split("=", 1)[1].strip() for line in _creds.split("\n") if line.strip().startswith("aws_session_token")][0]
_region = file.read("env/AWS_REGION").strip()
_account_id = file.read("env/AWS_ACCOUNT_ID").strip()
_admin_role_arn = file.read("env/ADMIN_ROLE_ARN").strip()
_private_subnet_ids = [
    file.read("env/PRIVATE_SUBNET_ID_A").strip()
    file.read("env/PRIVATE_SUBNET_ID_B").strip()
]
_longhorn_package = "ghcr.io/hops-ops/longhorn-stack:v0.1.0"

_now = str(int(math.floor(datetime.ticks())))
_test_name = "e2e-cow-" + _now
_cluster_name = "e2e-cow-db-" + _now
_namespace = "default"

_nvme_userdata = """MIME-Version: 1.0
Content-Type: multipart/mixed; boundary="HOPSNODE"

--HOPSNODE
Content-Type: text/x-shellscript; charset="us-ascii"

#!/bin/bash
set -euxo pipefail

dnf install -y iscsi-initiator-utils nvme-cli
systemctl enable --now iscsid

modprobe nvme_tcp || true
modprobe vfio_pci || true
modprobe uio_pci_generic || true
cat >/etc/modules-load.d/longhorn-v2.conf <<'EOF'
nvme_tcp
vfio_pci
uio_pci_generic
EOF

echo 1024 > /sys/kernel/mm/hugepages/hugepages-2048kB/nr_hugepages
sysctl -w vm.nr_hugepages=1024
cat >/etc/sysctl.d/99-longhorn-hugepages.conf <<'EOF'
vm.nr_hugepages = 1024
EOF

--HOPSNODE--
"""

_items = [
    metav1alpha1.E2ETest {
        metadata.name = "psql-cow-e2e"
        spec = {
            crossplane.autoUpgrade.channel = "Rapid"
            defaultConditions = ["Ready"]
            timeoutSeconds = 7200
            cleanupTimeoutSeconds = 3600
            skipDelete = True

            initResources = [
                {
                    apiVersion = "v1"
                    kind = "Secret"
                    metadata = {
                        name = "provider-helm-aws"
                        namespace = "crossplane-system"
                    }
                    data = {
                        AWS_ACCESS_KEY_ID = base64.encode(_aws_access_key_id)
                        AWS_SECRET_ACCESS_KEY = base64.encode(_aws_secret_access_key)
                        AWS_SESSION_TOKEN = base64.encode(_aws_session_token)
                    }
                }
                {
                    apiVersion = "pkg.crossplane.io/v1beta1"
                    kind = "DeploymentRuntimeConfig"
                    metadata.name = "provider-helm-public-ecr"
                    spec.deploymentTemplate.spec = {
                        selector.matchLabels = {
                            "pkg.crossplane.io/provider" = "provider-helm-public-ecr"
                        }
                        template.metadata.labels = {
                            "pkg.crossplane.io/provider" = "provider-helm-public-ecr"
                        }
                        template.spec.containers = [
                            {
                                name = "package-runtime"
                                env = [
                                    {
                                        name = "AWS_ACCESS_KEY_ID"
                                        valueFrom.secretKeyRef = {name = "provider-helm-aws", key = "AWS_ACCESS_KEY_ID"}
                                    }
                                    {
                                        name = "AWS_SECRET_ACCESS_KEY"
                                        valueFrom.secretKeyRef = {name = "provider-helm-aws", key = "AWS_SECRET_ACCESS_KEY"}
                                    }
                                    {
                                        name = "AWS_SESSION_TOKEN"
                                        valueFrom.secretKeyRef = {name = "provider-helm-aws", key = "AWS_SESSION_TOKEN"}
                                    }
                                    {name = "AWS_REGION", value = "us-east-1"}
                                    {name = "AWS_DEFAULT_REGION", value = "us-east-1"}
                                    {name = "AWS_EC2_METADATA_DISABLED", value = "true"}
                                ]
                            }
                        ]
                    }
                }
                {
                    apiVersion = "pkg.crossplane.io/v1"
                    kind = "Configuration"
                    metadata.name = "aws-eks-cluster"
                    spec.package = "ghcr.io/hops-ops/aws-eks-cluster:v0.10.1"
                }
                {
                    apiVersion = "pkg.crossplane.io/v1"
                    kind = "Configuration"
                    metadata.name = "hops-ops-volume-snapshot-stack"
                    spec.package = "ghcr.io/hops-ops/volume-snapshot-stack:v0.1.4"
                }
                {
                    apiVersion = "pkg.crossplane.io/v1"
                    kind = "Configuration"
                    metadata.name = "hops-ops-cert-stack"
                    spec.package = "ghcr.io/hops-ops/cert-stack:v0.5.2"
                }
                {
                    apiVersion = "pkg.crossplane.io/v1"
                    kind = "Configuration"
                    metadata.name = "hops-ops-longhorn-stack"
                    spec.package = _longhorn_package
                }
            ]

            extraResources = [
                {
                    apiVersion = "v1"
                    kind = "Secret"
                    metadata = {name = "aws-creds", namespace = _namespace}
                    data.creds = _base64_creds
                }
                {
                    apiVersion = "aws.m.upbound.io/v1beta1"
                    kind = "ProviderConfig"
                    metadata = {name = "default", namespace = _namespace}
                    spec.credentials = {
                        source = "Secret"
                        secretRef = {namespace = _namespace, name = "aws-creds", key = "creds"}
                    }
                }
                {
                    apiVersion = "kubernetes.m.crossplane.io/v1alpha1"
                    kind = "ProviderConfig"
                    metadata = {name = "default", namespace = "default"}
                    spec.credentials.source = "InjectedIdentity"
                }
                {
                    apiVersion = "pkg.crossplane.io/v1beta1"
                    kind = "DeploymentRuntimeConfig"
                    metadata.name = "crossplane-contrib-provider-kubernetes"
                    spec.serviceAccountTemplate.metadata.name = "crossplane-contrib-provider-kubernetes"
                }
                {
                    apiVersion = "v1"
                    kind = "ServiceAccount"
                    metadata = {
                        name = "crossplane-contrib-provider-kubernetes"
                        namespace = "crossplane-system"
                    }
                }
                {
                    apiVersion = "rbac.authorization.k8s.io/v1"
                    kind = "ClusterRoleBinding"
                    metadata.name = "crossplane-contrib-provider-kubernetes-admin"
                    roleRef = {
                        apiGroup = "rbac.authorization.k8s.io"
                        kind = "ClusterRole"
                        name = "cluster-admin"
                    }
                    subjects = [{
                        kind = "ServiceAccount"
                        name = "crossplane-contrib-provider-kubernetes"
                        namespace = "crossplane-system"
                    }]
                }
                {
                    apiVersion = "pkg.crossplane.io/v1"
                    kind = "Provider"
                    metadata.name = "crossplane-contrib-provider-kubernetes"
                    spec = {
                        package = "xpkg.crossplane.io/crossplane-contrib/provider-kubernetes:v1.2.0"
                        runtimeConfigRef.name = "crossplane-contrib-provider-kubernetes"
                    }
                }
                {
                    apiVersion = "pkg.crossplane.io/v1"
                    kind = "Provider"
                    metadata.name = "crossplane-contrib-provider-helm"
                    spec = {
                        package = "xpkg.crossplane.io/crossplane-contrib/provider-helm:v1.6.0"
                        runtimeConfigRef.name = "provider-helm-public-ecr"
                    }
                }
                {
                    apiVersion = "aws.hops.ops.com.ai/v1alpha1"
                    kind = "EKSCluster"
                    metadata = {name = _test_name, namespace = _namespace}
                    spec = {
                        adminRoleArn = _admin_role_arn
                        clusterName = _test_name
                        region = _region
                        accountId = _account_id
                        version = "1.35"
                        subnetIds = _private_subnet_ids
                        providerConfigRef = {name = "default", kind = "ProviderConfig"}
                        kubernetesProviderConfigRef = {name = "default", kind = "ProviderConfig"}
                        tags = {
                            e2etest = "true"
                            "test-run" = _now
                            repo = "https://github.com/hops-ops/psql-stack"
                        }
                        publicAccess = True
                        oidc.enabled = True
                        fargate = {
                            enabled = True
                            profileName = "a-bootstrap"
                            subnetIds = [_private_subnet_ids[0]]
                        }
                        karpenter = {
                            enabled = True
                            values.settings.featureGates.nodeOverlay = True
                            nodeClasses.storageNvme = {
                                enabled = True
                                name = "hops-storage-nvme"
                                amiFamily = "AL2023"
                                amiSelectorTerms = [{alias = "al2023@latest"}]
                                userData = _nvme_userdata
                            }
                        }
                    }
                }
                {
                    apiVersion = "hops.ops.com.ai/v1alpha1"
                    kind = "VolumeSnapshotStack"
                    metadata = {name = "snapshot", namespace = _namespace}
                    spec = {
                        clusterName = _test_name
                        labels = {
                            "hops.ops.com.ai/e2etest" = "true"
                            "hops.ops.com.ai/test-run" = _now
                        }
                    }
                }
                {
                    apiVersion = "hops.ops.com.ai/v1alpha1"
                    kind = "CertStack"
                    metadata = {name = "cert", namespace = _namespace}
                    spec = {
                        clusterName = _test_name
                        labels = {
                            "hops.ops.com.ai/e2etest" = "true"
                            "hops.ops.com.ai/test-run" = _now
                        }
                    }
                }
            ]

            manifests = [
                {
                    apiVersion = "hops.ops.com.ai/v1alpha1"
                    kind = "LonghornStack"
                    metadata = {name = "longhorn", namespace = _namespace}
                    spec = {
                        clusterName = _test_name
                        labels = {
                            "hops.ops.com.ai/e2etest" = "true"
                            "hops.ops.com.ai/test-run" = _now
                        }
                        storage.replicaCount = 1
                        nodePool.limits = {cpu = "16", memory = "64Gi"}
                    }
                }
                {
                    apiVersion = "hops.ops.com.ai/v1alpha1"
                    kind = "PSQLStack"
                    metadata = {name = _test_name, namespace = _namespace}
                    spec = {
                        clusterName = _test_name
                        storageBackend = "longhorn"
                        labels = {
                            "hops.ops.com.ai/e2etest" = "true"
                            "hops.ops.com.ai/test-run" = _now
                        }
                    }
                }
                {
                    apiVersion = "hops.ops.com.ai/v1alpha1"
                    kind = "PSQLCluster"
                    metadata = {name = _cluster_name, namespace = _namespace}
                    spec = {
                        clusterName = _test_name
                        labels = {
                            "hops.ops.com.ai/e2etest" = "true"
                            "hops.ops.com.ai/test-run" = _now
                        }
                        storage = {size = "10Gi", class = "longhorn-v2"}
                        branching.snapshotClassName = "longhorn-snap"
                        scaleToZero.enabled = False
                    }
                }
            ]
        }
    }
]

items = _items
