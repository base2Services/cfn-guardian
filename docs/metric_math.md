# Metric Math Alarms

A metric math alarm alarms on an expression over several metrics instead of on a
single metric, e.g. an error rate (errors / requests) rather than an error count.
A count scales with traffic, so a threshold that is quiet on a normal day fires on
every busy one; a rate does not.

## How It Works

Instead of `MetricName`, `Namespace`, `Dimensions` and `Statistic`, the alarm emits
the CloudFormation `Metrics` property with:

1. One `MetricStat` query per entry in `ExpressionMetrics` (`ReturnData: false`)
2. The `MetricExpression` that combines them (`ReturnData: true`), which is what the
   `Threshold` is compared against

Unlike [search expressions](search_expressions.md), every metric is named
explicitly, which is what CloudWatch requires for alarms.

## Configuration

| Property | Required | Description |
| --- | --- | --- |
| `MetricExpression` | Yes | A CloudWatch [metric math](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/using-metric-math.html) expression referring to the metrics by id. |
| `ExpressionMetrics` | Yes | Map of id to metric. Ids must start with a lowercase letter; `expression` is reserved. Every metric must be used by the expression. |

Each metric in `ExpressionMetrics` takes:

| Property | Required | Default |
| --- | --- | --- |
| `MetricName` | Yes | - |
| `Namespace` | No | the alarm's namespace (from its resource group) |
| `Dimensions` | No | the alarm's dimensions. `{}` for none. Supports `${Resource::...}` [variables](variables.md). |
| `Statistic` / `ExtendedStatistic` | No | the alarm's statistic |
| `Unit` | No | - |

Every metric uses the alarm's `Period`.

`MetricExpression` cannot be combined with `SearchExpression` or `AnomalyDetection`.

## Example: TLS handshake failure rate on an ALB

Percentage of new connections that failed TLS negotiation, ignoring periods with 50
or fewer failures so a quiet night can't produce a large percentage:

```yaml
Resources:
  ApplicationTargetGroup:
    - Id: targetgroup/my-tg/0123456789abcdef
      LoadBalancer: app/my-alb/0123456789abcdef

Templates:
  ApplicationTargetGroup:
    ClientTlsNegotiationErrorRate:
      MetricExpression: IF(m1 > 50, 100 * m1 / m2, 0)
      ExpressionMetrics:
        m1:
          MetricName: ClientTLSNegotiationErrorCount
          Dimensions:
            LoadBalancer: ${Resource::LoadBalancer}
          Statistic: Sum
        m2:
          MetricName: NewConnectionCount
          Dimensions:
            LoadBalancer: ${Resource::LoadBalancer}
          Statistic: Sum
      Threshold: 15
      Period: 300
      EvaluationPeriods: 3
      TreatMissingData: notBreaching
      AlarmAction: Warning
```

`Dimensions` is set on each metric here because the ApplicationTargetGroup default
dimensions are TargetGroup + LoadBalancer, and these load balancer metrics only exist
with the LoadBalancer dimension alone.

## Converting an existing alarm

Override the alarm with `MetricExpression` and `ExpressionMetrics`. The alarm keeps its
name and logical id, so CloudFormation updates it in place.

## Limitations

- CloudWatch alarms do not accept `SEARCH()`; name every metric in `ExpressionMetrics`.
- The expression must return a single time series.
