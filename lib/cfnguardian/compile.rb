require 'yaml'
require 'fileutils'
require 'cfnguardian/string'
require 'cfnguardian/stacks/resources'
require 'cfnguardian/stacks/main'
require 'cfnguardian/models/composite'
require 'cfnguardian/resources/base'
require 'cfnguardian/resources/acm'
require 'cfnguardian/resources/apigateway'
require 'cfnguardian/resources/application_targetgroup'
require 'cfnguardian/resources/amazonmq_broker'
require 'cfnguardian/resources/autoscaling_group'
require 'cfnguardian/resources/cloudfront_distribution'
require 'cfnguardian/resources/autoscaling_group'
require 'cfnguardian/resources/domain_expiry'
require 'cfnguardian/resources/dms_task'
require 'cfnguardian/resources/dms_cluster'
require 'cfnguardian/resources/documentdb_cluster'
require 'cfnguardian/resources/dynamodb_table'
require 'cfnguardian/resources/ec2_instance'
require 'cfnguardian/resources/ecs_cluster'
require 'cfnguardian/resources/ecs_service'
require 'cfnguardian/resources/ecs_scheduled_task'
require 'cfnguardian/resources/eks_container_insights'
require 'cfnguardian/resources/elastic_file_system'
require 'cfnguardian/resources/elasticache_replication_group'
require 'cfnguardian/resources/elastic_loadbalancer'
require 'cfnguardian/resources/http'
require 'cfnguardian/resources/websocket'
require 'cfnguardian/resources/internal_http'
require 'cfnguardian/resources/port'
require 'cfnguardian/resources/internal_port'
require 'cfnguardian/resources/nrpe'
require 'cfnguardian/resources/kafka_cluster'
require 'cfnguardian/resources/kafka_topic'
require 'cfnguardian/resources/lambda'
require 'cfnguardian/resources/network_targetgroup'
require 'cfnguardian/resources/rds_cluster'
require 'cfnguardian/resources/rds_cluster_instance'
require 'cfnguardian/resources/rds_instance'
require 'cfnguardian/resources/redshift_cluster'
require 'cfnguardian/resources/sql'
require 'cfnguardian/resources/sqs_queue'
require 'cfnguardian/resources/log_group'
require 'cfnguardian/resources/sftp'
require 'cfnguardian/resources/internal_sftp'
require 'cfnguardian/resources/tls'
require 'cfnguardian/resources/azure_file'
require 'cfnguardian/resources/amazonmq_rabbitmq'
require 'cfnguardian/resources/batch'
require 'cfnguardian/resources/glue'
require 'cfnguardian/resources/step_functions'
require 'cfnguardian/resources/vpn_tunnel'
require 'cfnguardian/resources/vpn_connection'
require 'cfnguardian/resources/elastic_search'
require 'cfnguardian/resources/jenkins'
require 'cfnguardian/version'
require 'cfnguardian/error'


module CfnGuardian
  class Compile
    include Logging
    
    attr_reader :cost, :resources, :topics, :global_tags
    
    def initialize(config_file, check_resources_exist)
      config = YAML.load_file(config_file)
            
      @resource_groups = config.fetch('Resources',{})
      @composites = config.fetch('Composites',{})
      @templates = config.fetch('Templates',{})
      @topics = config.fetch('Topics',{})
      @maintenance_groups = config.fetch('MaintenanceGroups', {})
      @event_subscriptions = config.fetch('EventSubscriptions', {})
      @global_tags = config.fetch('GlobalTags', {})
      @check_resources_exist = check_resources_exist
      @errors = []
      
      # Make sure the default topics exist if they aren't supplied in the alarms.yaml
      %w(Critical Warning Task Informational Events).each do |topic|
        @topics[topic] = '' unless @topics.has_key?(topic)
      end

      @resources = []
      @stacks = []
      @checks = []
      @ssm_parameters = []
      
      @cost = 0
    end
    
    def get_resources
      @resource_groups.each do |group,resources|
        resources.each do |resource|
          if !resource.has_key?('Id')
            if !resource.has_key?('Hosts')
              @errors << "CfnGuardian::NoIdKeyForResourceError - resource: #{resource} in resource group: #{group} doesn't have the `Id:` key"
              next
            else
              resource['Hosts'].each { |host|
                if !host.has_key?('Id')
                  @errors << "CfnGuardian::NoIdKeyForResourceError - resource: #{resource} in resource group: #{group} doesn't have the `Id:` key"
                  next
                end
              }
              
            end
          end
          
          begin
            resource_class = Kernel.const_get("CfnGuardian::Resource::#{group}").new(resource)
          rescue NameError => e
            if @templates.has_key?(group) && @templates[group].has_key?('Inherit')
              begin
                resource_class = Kernel.const_get("CfnGuardian::Resource::#{@templates[group]['Inherit']}").new(resource, group)
                logger.debug "Inherited resource group #{@templates[group]['Inherit']} for group #{group}"
              rescue NameError => e
                logger.fatal "'#{@templates[group]['Inherit']}' resource group doesn't exist and is unable to be inherited from"
                exit(1)
              end
            else
              logger.error(e)
              next
            end
          end

          if @check_resources_exist && !resource_class.resource_exists?
            @errors << "CfnGuardian::ResourceNotExistsError - #{group} #{resource['Id']} doesn't exist"
          end
          
          template_overides = @templates.has_key?(group) ? @templates[group] : {}
          @resources.concat resource_class.get_alarms(group,template_overides)

          @resources.concat resource_class.get_metric_filters()
          @resources.concat resource_class.get_events()

          event_subscriptions = @event_subscriptions.has_key?(group) ? @event_subscriptions[group] : {}
          @resources.concat resource_class.get_event_subscriptions(group,event_subscriptions)
          
          @checks.concat resource_class.get_checks()

          @cost += resource_class.get_cost
        end
      end

      # Add default event subscriptions
      @resources.concat generate_default_event_subscriptions()
      
      @maintenance_groups.each do |maintenance_group,resource_groups|
        resource_groups.each do |group, alarms|
          if group == 'Schedules' 
            next
          end
          alarms.each do |alarm, resources|
            resources.each do |resource|

              res = @resources.find {|r| 
                (r.type == 'Alarm') && 
                (r.group == group && r.name == alarm) &&
                (r.resource_id == resource['Id'] || (!resource['Name'].nil? && r.resource_name == resource['Name']))}

              unless res.nil?
                res.maintenance_groups.append("#{maintenance_group}MaintenanceGroup")
              end
              
            end
          end
        end
      end
      
      @composites.each do |name,params|
        @resources.push CfnGuardian::Models::Composite.new(name,params)
        @cost += 0.50
      end
      
      @ssm_parameters = @resources.select {|resource| resource.type == 'Event'}.map {|event| event.ssm_parameters}.flatten.uniq

      validate_resources()

      if @errors.any?
        raise CfnGuardian::ValidationError, "#{@errors.size} errors found\n[*] #{@errors.join("\n[*] ")}"
      end
    end
    
    def alarms
      @resources.select {|resource| resource.type == 'Alarm'}
    end

    def validate_resources()
      @resources.each do |resource|
        case resource.type
        when 'Alarm'
          unless [true, false].include?(resource.anomaly_detection)
            @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} has invalid AnomalyDetection value '#{resource.anomaly_detection.inspect}'. Must be a boolean (true or false)."
          end

          unless resource.standard_deviation.nil?
            if !resource.standard_deviation.is_a?(Numeric) || !resource.standard_deviation.finite? || resource.standard_deviation <= 0
              @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} has invalid StandardDeviation '#{resource.standard_deviation}'. Must be a finite positive number."
            elsif resource.anomaly_detection != true
              @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} sets StandardDeviation but AnomalyDetection is not true. StandardDeviation only applies to anomaly detection alarms; either remove it or set AnomalyDetection: true."
            end
          end

          if resource.search_expression && resource.anomaly_detection == true
            @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} cannot set both SearchExpression and AnomalyDetection. They both rely on the mutually exclusive Metrics property."
          end

          if !resource.metric_expression.nil? || !resource.expression_metrics.nil?
            validate_metric_math(resource)
          elsif resource.search_expression
            if !resource.search_expression.is_a?(String) || resource.search_expression.strip.empty?
              @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} has an invalid SearchExpression. Must be a non-empty string."
            end
            if resource.search_aggregation
              valid_aggregations = %w(MAX MIN AVG SUM)
              normalized = resource.search_aggregation.to_s.upcase
              if valid_aggregations.include?(normalized)
                resource.search_aggregation = normalized
              else
                @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} has invalid SearchAggregation '#{resource.search_aggregation}'. Must be one of: #{valid_aggregations.join(', ')}."
              end
            end
          elsif resource.anomaly_detection == true
            valid_operators = %w(GreaterThanUpperThreshold LessThanLowerOrGreaterThanUpperThreshold LessThanLowerThreshold)
            unless valid_operators.include?(resource.comparison_operator)
              @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} has invalid ComparisonOperator '#{resource.comparison_operator}' for an AnomalyDetection alarm. Must be one of: #{valid_operators.join(', ')}."
            end

            if resource.threshold_overridden
              @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} cannot set both Threshold and AnomalyDetection. Anomaly detection alarms use StandardDeviation to size the expected band instead of a static Threshold."
            end

            %w(metric_name namespace).each do |property|
              if resource.send(property).nil?
                @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} has nil value for property #{property.to_camelcase}. This could be due to incorrect spelling of a default alarm name or missing property #{property.to_camelcase} on a new alarm."
              end
            end
          else
            anomaly_only_operators = %w(GreaterThanUpperThreshold LessThanLowerOrGreaterThanUpperThreshold LessThanLowerThreshold)
            if anomaly_only_operators.include?(resource.comparison_operator)
              @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} has ComparisonOperator '#{resource.comparison_operator}' which requires AnomalyDetection to be true. Either set AnomalyDetection: true or use a static-threshold ComparisonOperator."
            end

            %w(metric_name namespace).each do |property|
              if resource.send(property).nil?
                @errors << "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id} has nil value for property #{property.to_camelcase}. This could be due to incorrect spelling of a default alarm name or missing property #{property.to_camelcase} on a new alarm."
              end
            end
          end
        when 'Check'
          # no validation check yet
        when 'Event'
          # no validation check yet
        when 'Composite'
          # no validation check yet
        when 'EventSubscription'
          # no validation check yet
        when 'MetricFilter'
          # no validation check yet
        end
      end
    end
    
    def validate_metric_math(resource)
      prefix = "CfnGuardian::AlarmPropertyError - alarm #{resource.name} for resource #{resource.resource_id}"

      if !resource.metric_expression.is_a?(String) || resource.metric_expression.strip.empty?
        @errors << "#{prefix} has an invalid MetricExpression. Must be a non-empty string; ExpressionMetrics needs a MetricExpression to combine them."
      end

      if resource.search_expression
        @errors << "#{prefix} cannot set both MetricExpression and SearchExpression. They both rely on the mutually exclusive Metrics property."
      end

      if resource.anomaly_detection == true
        @errors << "#{prefix} cannot set both MetricExpression and AnomalyDetection. They both rely on the mutually exclusive Metrics property."
      end

      anomaly_only_operators = %w(GreaterThanUpperThreshold LessThanLowerOrGreaterThanUpperThreshold LessThanLowerThreshold)
      if anomaly_only_operators.include?(resource.comparison_operator)
        @errors << "#{prefix} has ComparisonOperator '#{resource.comparison_operator}' which is only valid for AnomalyDetection alarms."
      end

      metrics = resource.expression_metrics
      if !metrics.is_a?(Hash) || metrics.empty?
        @errors << "#{prefix} has a MetricExpression but no ExpressionMetrics. Define each metric the expression uses, keyed by its id (e.g. m1)."
        return
      end

      expression_id = CfnGuardian::Stacks::Resources::METRIC_MATH_EXPRESSION_ID
      metrics.each do |id, metric|
        # CloudWatch metric data query ids must start with a lowercase letter.
        unless id.to_s.match?(/\A[a-z][a-zA-Z0-9_]*\z/)
          @errors << "#{prefix} has invalid ExpressionMetrics id '#{id}'. Must start with a lowercase letter and contain only letters, numbers and underscores."
        end

        if id.to_s == expression_id
          @errors << "#{prefix} uses the reserved ExpressionMetrics id '#{expression_id}'."
        end

        unless metric.is_a?(Hash)
          @errors << "#{prefix} has invalid ExpressionMetrics entry '#{id}'. Must be a map with at least MetricName."
          next
        end

        unknown = metric.keys - %w(MetricName Namespace Dimensions Statistic ExtendedStatistic Unit)
        if unknown.any?
          @errors << "#{prefix} has ExpressionMetrics entry '#{id}' with unsupported properties #{unknown.join(', ')}. Allowed: MetricName, Namespace, Dimensions, Statistic, ExtendedStatistic, Unit (every metric uses the alarm's Period)."
        end

        if !metric['MetricName'].is_a?(String) || metric['MetricName'].strip.empty?
          @errors << "#{prefix} has ExpressionMetrics entry '#{id}' without a MetricName."
        end

        if metric['Namespace'].nil? && resource.namespace.nil?
          @errors << "#{prefix} has ExpressionMetrics entry '#{id}' without a Namespace, and the alarm has no default Namespace."
        end

        if metric.has_key?('Dimensions') && !metric['Dimensions'].is_a?(Hash)
          @errors << "#{prefix} has ExpressionMetrics entry '#{id}' with invalid Dimensions. Must be a map of dimension name to value."
        end

        if resource.metric_expression.is_a?(String) && !resource.metric_expression.match?(/(?<![A-Za-z0-9_])#{Regexp.escape(id.to_s)}(?![A-Za-z0-9_])/)
          @errors << "#{prefix} defines ExpressionMetrics entry '#{id}' that the MetricExpression never uses."
        end
      end
    end

    def compile_templates(template_file)      
      main_stack = CfnGuardian::Stacks::Main.new()
      main_stack.build_template(@stacks,@checks,@topics,@maintenance_groups,@ssm_parameters)
      
      resource_stack = CfnGuardian::Stacks::Resources.new(main_stack.template)
      resource_stack.build_template(@resources)

      valid = main_stack.template.validate
      FileUtils.mkdir_p 'out'
      File.write("out/#{template_file}", JSON.parse(valid.to_json).to_yaml)
    end

    def load_parameters(options)
      parameters = {}
      # Load sns topic parameters in order of preference
      @topics.each do |key, value|
        # if parameter is passed in as a command line option
        if options.has_key?("sns_#{key.downcase}")
          parameters[key.to_sym] = options["sns_#{key.downcase}"]
        # if parameter is in config
        elsif !value.empty?
          parameters[key.to_sym] = value
        # if parameter is set as environment variable
        elsif ENV.has_key?("GUARDIAN_TOPIC_#{key.upcase}")
          parameters[key.to_sym] = ENV["GUARDIAN_TOPIC_#{key.upcase}"]
        end
      end

      return parameters
    end

    def genrate_template_config(parameters)
      template = {
        Tags: {
          'guardian:version': CfnGuardian::VERSION
        }
      }

      if ENV.has_key?('CODEBUILD_RESOLVED_SOURCE_VERSION')
        template[:Tags][:'guardian:config:commit'] = ENV['CODEBUILD_RESOLVED_SOURCE_VERSION']
      end

      unless parameters.empty?
        template[:Parameters] = parameters
      end

      File.write("out/template-config.guardian.json", template.to_json)
    end
       
    def generate_default_event_subscriptions()
      # List of Classes which default events should be deployed
      default_resource_classes = ['CfnGuardian::Resource::Acm']
      default_event_subscriptions = []

      default_resource_classes.each do |resource_class|
        resource_instance = Kernel.const_get(resource_class).new({"Id"=>resource_class}) # Dummy ID 
        default_event_subscriptions.concat(resource_instance.default_event_subscriptions())
      end

      return default_event_subscriptions
    end

  end
end
