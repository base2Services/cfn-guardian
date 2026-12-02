require 'spec_helper'
require 'json'
require 'yaml'
require 'tmpdir'
require 'term/ansicolor'
require 'cfnguardian/log'
require 'cfnguardian/models/alarm'
require 'cfnguardian/stacks/resources'
require 'cfnguardian/resources/base'
require 'cfnguardian/resources/application_targetgroup'
require 'cfnguardian/tagger'
require 'cfnguardian/compile'
require 'aws-sdk-cloudwatch'
require 'cfnguardian/display_formatter'

RSpec.describe 'Metric math alarm support' do
  let(:tls_expression) { 'IF(m1 > 50, 100 * m1 / m2, 0)' }
  let(:tls_metrics) do
    {
      'm1' => {
        'MetricName' => 'ClientTLSNegotiationErrorCount',
        'Dimensions' => { 'LoadBalancer' => '${Resource::LoadBalancer}' },
        'Statistic' => 'Sum'
      },
      'm2' => {
        'MetricName' => 'NewConnectionCount',
        'Dimensions' => { 'LoadBalancer' => '${Resource::LoadBalancer}' },
        'Statistic' => 'Sum'
      }
    }
  end

  describe CfnGuardian::Models::BaseAlarm do
    let(:alarm) { CfnGuardian::Models::BaseAlarm.new({ 'Id' => 'test-resource' }) }

    it 'initializes metric_expression and expression_metrics to nil' do
      expect(alarm.metric_expression).to be_nil
      expect(alarm.expression_metrics).to be_nil
    end
  end

  describe CfnGuardian::Stacks::Resources do
    let(:template) { CfnDsl::CloudFormationTemplate.new }
    let(:stack) { CfnGuardian::Stacks::Resources.new(template) }
    let(:resource) { { 'Id' => 'targetgroup/tg/abc', 'LoadBalancer' => 'app/alb/123' } }
    let(:alarm) do
      a = CfnGuardian::Models::ApplicationTargetGroupAlarm.new(resource)
      a.name = 'ClientTlsNegotiationErrors'
      a.threshold = 15
      a.period = 300
      a.evaluation_periods = 3
      a.alarm_action = 'Warning'
      a.maintenance_groups = []
      a.metric_expression = tls_expression
      a.expression_metrics = {
        'm1' => { 'MetricName' => 'ClientTLSNegotiationErrorCount', 'Dimensions' => { 'LoadBalancer' => 'app/alb/123' }, 'Statistic' => 'Sum' },
        'm2' => { 'MetricName' => 'NewConnectionCount', 'Dimensions' => { 'LoadBalancer' => 'app/alb/123' }, 'Statistic' => 'Sum' }
      }
      a
    end

    def alarm_props
      stack.build_template([alarm])
      JSON.parse(template.to_json)['Resources'].values.first['Properties']
    end

    it 'emits Metrics instead of the single-metric properties' do
      props = alarm_props
      expect(props).to have_key('Metrics')
      %w(Dimensions MetricName Namespace Statistic Period ThresholdMetricId).each do |key|
        expect(props).not_to have_key(key)
      end
      expect(props['Threshold']).to eq(15)
    end

    it 'emits a MetricStat per metric and the expression, with no SEARCH' do
      metrics = alarm_props['Metrics']
      expect(metrics.length).to eq(3)

      m1 = metrics.find { |m| m['Id'] == 'm1' }
      expect(m1['ReturnData']).to eq(false)
      expect(m1['MetricStat']).to eq(
        'Metric' => {
          'Namespace' => 'AWS/ApplicationELB',
          'MetricName' => 'ClientTLSNegotiationErrorCount',
          'Dimensions' => [{ 'Name' => 'LoadBalancer', 'Value' => 'app/alb/123' }]
        },
        'Period' => 300,
        'Stat' => 'Sum'
      )

      expression = metrics.find { |m| m['Id'] == 'expression' }
      expect(expression['Expression']).to eq(tls_expression)
      expect(expression['ReturnData']).to eq(true)
      expect(metrics.map { |m| m['Expression'].to_s }.join).not_to include('SEARCH')
      expect(metrics.count { |m| m['ReturnData'] }).to eq(1)
    end

    it "defaults a metric's Namespace, Dimensions, Statistic and Period to the alarm's" do
      alarm.statistic = 'Maximum'
      alarm.expression_metrics = { 'm1' => { 'MetricName' => 'RequestCount' } }
      alarm.metric_expression = 'm1'
      stat = alarm_props['Metrics'].find { |m| m['Id'] == 'm1' }['MetricStat']

      expect(stat['Metric']['Namespace']).to eq('AWS/ApplicationELB')
      expect(stat['Metric']['Dimensions']).to contain_exactly(
        { 'Name' => 'TargetGroup', 'Value' => 'targetgroup/tg/abc' },
        { 'Name' => 'LoadBalancer', 'Value' => 'app/alb/123' }
      )
      expect(stat['Stat']).to eq('Maximum')
      expect(stat['Period']).to eq(300)
    end

    it 'omits Dimensions when a metric sets an empty map' do
      alarm.expression_metrics = { 'm1' => { 'MetricName' => 'RequestCount', 'Dimensions' => {} } }
      alarm.metric_expression = 'm1'
      stat = alarm_props['Metrics'].find { |m| m['Id'] == 'm1' }['MetricStat']
      expect(stat['Metric']).not_to have_key('Dimensions')
    end
  end

  describe 'Dimension variable interpolation' do
    let(:resource) { { 'Id' => 'targetgroup/tg/abc', 'LoadBalancer' => 'app/alb/123' } }
    let(:resource_class) { CfnGuardian::Resource::ApplicationTargetGroup.new(resource) }

    it 'interpolates ${Resource::...} in expression metric dimensions' do
      overrides = {
        'ClientTlsNegotiationErrors' => {
          'MetricExpression' => tls_expression,
          'ExpressionMetrics' => tls_metrics,
          'Threshold' => 15
        }
      }

      alarm = resource_class.get_alarms('ApplicationTargetGroup', overrides).find { |a| a.name == 'ClientTlsNegotiationErrors' }
      expect(alarm.expression_metrics['m1']['Dimensions']).to eq('LoadBalancer' => 'app/alb/123')
      expect(alarm.expression_metrics['m2']['Dimensions']).to eq('LoadBalancer' => 'app/alb/123')
    end

    it 'does not leak one resource\'s values into another sharing the same override' do
      overrides = { 'ClientTlsNegotiationErrors' => { 'MetricExpression' => tls_expression, 'ExpressionMetrics' => tls_metrics } }
      a = CfnGuardian::Resource::ApplicationTargetGroup.new({ 'Id' => 'tg/a', 'LoadBalancer' => 'app/a/1' }).get_alarms('ApplicationTargetGroup', overrides)
      b = CfnGuardian::Resource::ApplicationTargetGroup.new({ 'Id' => 'tg/b', 'LoadBalancer' => 'app/b/2' }).get_alarms('ApplicationTargetGroup', overrides)

      expect(a.find { |x| x.name == 'ClientTlsNegotiationErrors' }.expression_metrics['m1']['Dimensions']['LoadBalancer']).to eq('app/a/1')
      expect(b.find { |x| x.name == 'ClientTlsNegotiationErrors' }.expression_metrics['m1']['Dimensions']['LoadBalancer']).to eq('app/b/2')
      expect(tls_metrics['m1']['Dimensions']['LoadBalancer']).to eq('${Resource::LoadBalancer}')
    end
  end

  describe CfnGuardian::DisplayFormatter do
    let(:alarm) do
      a = CfnGuardian::Models::ApplicationTargetGroupAlarm.new({ 'Id' => 'tg/a', 'LoadBalancer' => 'app/a/1' })
      a.group = 'ApplicationTargetGroup'
      a.name = 'ClientTlsNegotiationErrors'
      a.threshold = 15
      a.period = 300
      a.metric_expression = tls_expression
      a.expression_metrics = {
        'm1' => { 'MetricName' => 'ClientTLSNegotiationErrorCount', 'Dimensions' => { 'LoadBalancer' => 'app/a/1' }, 'Statistic' => 'Sum' },
        'm2' => { 'MetricName' => 'NewConnectionCount', 'Dimensions' => { 'LoadBalancer' => 'app/a/1' }, 'Statistic' => 'Sum' }
      }
      a
    end

    # What describe_alarms returns for the alarm stacks/resources.rb generates.
    def deployed(alarm, expression: alarm.metric_expression, m2_name: 'NewConnectionCount')
      stat = ->(name) {
        Aws::CloudWatch::Types::MetricStat.new(
          metric: Aws::CloudWatch::Types::Metric.new(
            namespace: 'AWS/ApplicationELB', metric_name: name,
            dimensions: [Aws::CloudWatch::Types::Dimension.new(name: 'LoadBalancer', value: 'app/a/1')]
          ),
          period: 300, stat: 'Sum'
        )
      }
      Aws::CloudWatch::Types::MetricAlarm.new(
        alarm_name: CfnGuardian::CloudWatch.get_alarm_name(alarm),
        threshold: 15.0, evaluation_periods: 1, comparison_operator: 'GreaterThanThreshold',
        actions_enabled: true,
        metrics: [
          Aws::CloudWatch::Types::MetricDataQuery.new(id: 'm1', metric_stat: stat.('ClientTLSNegotiationErrorCount'), return_data: false),
          Aws::CloudWatch::Types::MetricDataQuery.new(id: 'm2', metric_stat: stat.(m2_name), return_data: false),
          Aws::CloudWatch::Types::MetricDataQuery.new(id: 'expression', expression: expression, return_data: true)
        ]
      )
    end

    it 'shows the expression and each metric instead of MetricName/Dimensions/Statistic' do
      rows = CfnGuardian::DisplayFormatter.new([alarm]).alarms.first[:rows].to_h
      expect(rows['MetricExpression']).to eq(tls_expression)
      expect(rows['Metric m1']).to eq('AWS/ApplicationELB ClientTLSNegotiationErrorCount Sum LoadBalancer=app/a/1')
      expect(rows).not_to have_key('MetricName')
      expect(rows).not_to have_key('Dimensions')
      expect(rows).not_to have_key('Statistic')
    end

    # compare_alarms colours each row green (match) or red (difference).
    def compared_rows(metric_alarm)
      rows = CfnGuardian::DisplayFormatter.new([alarm]).compare_alarms([metric_alarm]).first[:rows]
      rows.map {|r| [r[0].gsub(/\e\[\d+m/, ''), r[0].include?("\e[32m")] }.to_h
    end

    it 'matches a correctly deployed metric math alarm row by row' do
      rows = compared_rows(deployed(alarm))
      ['MetricExpression', 'Metric m1', 'Metric m2', 'Period', 'Threshold'].each do |name|
        expect(rows[name]).to eq(true), "expected #{name} to match"
      end
      %w(MetricName Dimensions Statistic Unit ExtendedStatistic).each do |name|
        expect(rows).not_to have_key(name)
      end
    end

    it 'reports a difference when the deployed expression differs' do
      rows = compared_rows(deployed(alarm, expression: '100 * m1 / m2'))
      expect(rows['MetricExpression']).to eq(false)
      expect(rows['Metric m1']).to eq(true)
    end

    it 'reports a difference when a deployed metric differs' do
      rows = compared_rows(deployed(alarm, m2_name: 'RequestCount'))
      expect(rows['Metric m2']).to eq(false)
      expect(rows['MetricExpression']).to eq(true)
    end
  end

  describe 'Tagging' do
    it 'tags a metric math alarm with the metrics it uses' do
      alarm = CfnGuardian::Models::ApplicationTargetGroupAlarm.new({ 'Id' => 'tg/a', 'LoadBalancer' => 'app/a/1' })
      alarm.expression_metrics = tls_metrics
      tagger = CfnGuardian::Tagger.allocate
      expect(tagger.get_tags(alarm, {})['guardian:alarm:metric']).to eq('ClientTLSNegotiationErrorCount,NewConnectionCount')
    end
  end

  describe 'Validation' do
    def compile_config(alarm_properties)
      config = {
        'Resources' => {
          'ApplicationTargetGroup' => [{ 'Id' => 'targetgroup/tg/abc', 'LoadBalancer' => 'app/alb/123' }]
        },
        'Templates' => {
          'ApplicationTargetGroup' => { 'ClientTlsNegotiationErrors' => alarm_properties }
        }
      }
      Dir.mktmpdir do |tmpdir|
        fixture = File.join(tmpdir, 'test_alarms.yaml')
        File.write(fixture, config.to_yaml)
        compile = CfnGuardian::Compile.new(fixture, false)
        compile.get_resources
        compile
      end
    end

    it 'accepts a metric math alarm without a top-level MetricName' do
      result = compile_config('MetricExpression' => tls_expression, 'ExpressionMetrics' => tls_metrics, 'Threshold' => 15)
      alarm = result.alarms.find { |a| a.name == 'ClientTlsNegotiationErrors' }
      expect(alarm.metric_name).to be_nil
      expect(alarm.metric_expression).to eq(tls_expression)
    end

    {
      'a blank MetricExpression' => [{ 'MetricExpression' => '  ' }, /invalid MetricExpression/],
      'ExpressionMetrics without a MetricExpression' => [{ 'MetricExpression' => nil }, /invalid MetricExpression/],
      'no ExpressionMetrics' => [{ 'ExpressionMetrics' => nil }, /no ExpressionMetrics/],
      'an id starting with a capital' => [{ 'MetricExpression' => 'M1 + m2', 'ExpressionMetrics' => nil, 'Extra' => { 'M1' => { 'MetricName' => 'A' }, 'm2' => { 'MetricName' => 'B' } } }, /invalid ExpressionMetrics id 'M1'/],
      'the reserved id' => [{ 'MetricExpression' => 'expression', 'ExpressionMetrics' => nil, 'Extra' => { 'expression' => { 'MetricName' => 'A' } } }, /reserved ExpressionMetrics id/],
      'a metric without MetricName' => [{ 'MetricExpression' => 'm1', 'ExpressionMetrics' => nil, 'Extra' => { 'm1' => { 'Statistic' => 'Sum' } } }, /without a MetricName/],
      'a metric the expression never uses' => [{ 'MetricExpression' => 'm1', 'ExpressionMetrics' => nil, 'Extra' => { 'm1' => { 'MetricName' => 'A' }, 'm11' => { 'MetricName' => 'B' } } }, /'m11' that the MetricExpression never uses/],
      'a per-metric Period' => [{ 'MetricExpression' => 'm1', 'ExpressionMetrics' => nil, 'Extra' => { 'm1' => { 'MetricName' => 'A', 'Period' => 60 } } }, /unsupported properties Period/],
      'SearchExpression as well' => [{ 'SearchExpression' => "SEARCH('x', 'Sum', 300)" }, /both MetricExpression and SearchExpression/],
      'AnomalyDetection as well' => [{ 'AnomalyDetection' => true }, /both MetricExpression and AnomalyDetection/]
    }.each do |description, (changes, error)|
      it "rejects #{description}" do
        properties = { 'MetricExpression' => tls_expression, 'ExpressionMetrics' => tls_metrics, 'Threshold' => 15 }
        extra = changes.delete('Extra')
        properties.merge!(changes)
        properties['ExpressionMetrics'] = extra if extra
        properties.compact!
        expect { compile_config(properties) }.to raise_error(CfnGuardian::ValidationError, error)
      end
    end
  end
end
