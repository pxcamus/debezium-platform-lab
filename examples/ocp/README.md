# OpenShift Local

The platform, a demo PostgreSQL source, an HTTP sink, a Kafka cluster and the CDC
dashboard on [OpenShift Local](https://developers.redhat.com/products/openshift-local)
(`crc`).

**Experimental.** Used on OpenShift Local 4.22 only. Single-node OpenShift and full
clusters are not covered.

## Before you start

These operators come from OperatorHub and must be there first:

| What | From OperatorHub |
|---|---|
| CloudNativePG | `cloudnative-pg` (certified operators), all namespaces |
| OpenTelemetry | Red Hat build of OpenTelemetry (`opentelemetry-product`) |

User workload monitoring must be enabled (`enableUserWorkload: true` in the
`cluster-monitoring-config` ConfigMap).

Strimzi is the exception: the profile installs it, from its Helm chart, with the Kafka
cluster (see [Kafka](#kafka)).

## Deploy

```shell
cp examples/ocp/.env.example .env
just ocp-releases   # what will be installed, without touching the cluster
just ocp
```

The platform is then at <http://dmp.apps-crc.testing>.

## Kafka

`components.kafka` installs two releases in the `kafka` namespace: the Strimzi operator
and a Kafka cluster with one node, `my-cluster`. Pipelines reach it at
`my-cluster-kafka-bootstrap.kafka.svc.cluster.local:9092`, without TLS or
authentication. There is no listener outside the cluster.

To install or update only these two releases:

```shell
just ocp --selector component=kafka-operator --selector component=kafka
```

What to know before installing:

- **Strimzi adds objects for the whole cluster**, not only for the `kafka` namespace:
  10 custom resource definitions, 7 cluster roles and 3 cluster role bindings.
- **The broker asks for 2 GiB of memory**, as request and as limit.
- **The broker volume is 10Gi** on this profile. On crc a volume is a directory on the
  disk of the virtual machine and the size is not enforced, so the real limit is that
  disk. To load real volumes, grow the disk (`crc config set disk-size <GiB>`, then
  `crc stop` and `crc start`) and set `DPL_KAFKA_STORAGE_SIZE` in `.env` before the
  first install. The size cannot be changed once the Kafka cluster exists.

To send a pipeline to Kafka, create in the platform a connection of type `KAFKA` with
the bootstrap address above, then a destination of type Kafka on that connection with
these two properties:

| Property | Value |
|---|---|
| `producer.key.serializer` | `org.apache.kafka.common.serialization.StringSerializer` |
| `producer.value.serializer` | `org.apache.kafka.common.serialization.StringSerializer` |

A second pipeline on the same database needs its own replication slot (`slot.name`). It
can use the same publication.

Tried on 2026-11-16 with Strimzi 1.3.1, Kafka 4.2.0 and Debezium Server 3.7.1.Final:
the snapshot of 40,018 rows gave 40,018 events; inserts, updates and deletes arrived;
after the pipeline pod was killed, rows written while it was down arrived once, with no
second snapshot. With the default JSON format, which repeats the schema in every event,
an event takes 3.4 to 4.7 KB in Kafka.

## Known limitations

| Limitation | Workaround in this profile | Waiting for |
|---|---|---|
| The conductor's in-UI monitoring panels do not render: the conductor cannot query a Prometheus that requires a bearer token and TLS | None. Metrics are in the console under Observe > Metrics | [dbz#3049](https://github.com/debezium/dbz/issues/3049) |
| The OpenTelemetry collector fails with the Red Hat collector image, which has no `nop` exporter | The upstream collector image is pinned | [dbz#3042](https://github.com/debezium/dbz/issues/3042) |
| The nightly Debezium Server image fails to start when the JMX exporter is enabled | Pipelines run `quay.io/debezium/server:3.7.1.Final` | [dbz#3043](https://github.com/debezium/dbz/issues/3043) |

Single sign-on (`components.sso`) is not available on this profile.
