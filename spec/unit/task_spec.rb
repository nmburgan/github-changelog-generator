# frozen_string_literal: true

describe GitHubChangelogGenerator::RakeTask do
  let(:output_path) { File.join(__dir__, "..", "tmp", "task_spec.output") }

  after { FileUtils.rm_rf(output_path) }

  it "passes the graphql setting on to the generator" do
    generator = instance_double(GitHubChangelogGenerator::Generator, compound_changelog: "log")
    allow(GitHubChangelogGenerator::Generator).to receive(:new).and_return(generator)
    described_class.new(:changelog_for_task_spec) do |config|
      config.user = "user"
      config.project = "project"
      config.output = output_path
      config.graphql = false
    end

    expect { Rake::Task[:changelog_for_task_spec].invoke }.to output(/Done!/).to_stdout

    expect(GitHubChangelogGenerator::Generator)
      .to have_received(:new).with(satisfy { |options| options[:graphql] == false })
  end
end
