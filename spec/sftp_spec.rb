require 'spec_helper'
require 'term/ansicolor'
require 'cfnguardian/log'
require 'cfnguardian/compile'

RSpec.describe 'SFTP check alarms' do
  def missing_data_by_alarm(alarms)
    alarms.map { |a| [a.name, a.treat_missing_data] }.to_h
  end

  shared_examples 'treats a silent check as unavailable' do
    it 'treats missing data as breaching on the Available alarm' do
      expect(missing_data_by_alarm(alarms)['Available']).to eq('breaching')
    end

    it 'leaves missing data untreated on the other alarms' do
      others = missing_data_by_alarm(alarms).reject { |name, _| name == 'Available' }
      expect(others.keys).to contain_exactly('ConnectionTime', 'FileExists', 'FileGetTime', 'FileBodyMatch')
      expect(others.values.uniq).to eq([nil])
    end

    it 'lets config override the Available alarm missing data treatment' do
      overridden = resource.get_alarms(group, { 'Available' => { 'TreatMissingData' => 'notBreaching' } })
      expect(missing_data_by_alarm(overridden)['Available']).to eq('notBreaching')
    end
  end

  let(:host) do
    { 'Id' => 'sftp.example.com', 'User' => 'monitor', 'File' => '/check/file', 'FileBodyMatch' => 'ok' }
  end

  describe CfnGuardian::Resource::SFTP do
    let(:group) { 'SFTP' }
    let(:resource) { described_class.new(host) }
    let(:alarms) { resource.get_alarms(group) }

    include_examples 'treats a silent check as unavailable'
  end

  describe CfnGuardian::Resource::InternalSFTP do
    let(:group) { 'InternalSFTP' }
    let(:resource) do
      described_class.new('Environment' => 'Prod', 'VpcId' => 'vpc-1234', 'Subnets' => ['subnet-1234'], 'Hosts' => [host])
    end
    let(:alarms) { resource.get_alarms(group) }

    include_examples 'treats a silent check as unavailable'
  end
end
