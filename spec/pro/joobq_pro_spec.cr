require "./spec_helper"

describe JoobQPro do
  describe "VERSION" do
    it "has a version" do
      JoobQPro::VERSION.should_not be_nil
    end
  end

  describe JoobQPro::RateLimit do
    it "creates rate limit configuration" do
      limit = JoobQPro::RateLimit.new(count: 100, period: 60.seconds)

      limit.count.should eq(100)
      limit.period.should eq(60.seconds)
    end

    it "generates keys for jobs" do
      limit = JoobQPro::RateLimit.new(count: 100, period: 60.seconds)
      key = limit.key_for("MyApp::ImportJob", "default")

      key.should eq("myapp_importjob:default")
    end
  end

  describe JoobQPro::Batch do
    it "creates a batch with unique ID" do
      batch = JoobQPro::Batch.new(durable_batch_service, description: "Test batch")

      batch.bid.should_not be_empty
      batch.description.should eq("Test batch")
      batch.status.should eq(JoobQPro::Batch::BatchStatus::Pending)
    end

    it "tracks job counts" do
      batch = JoobQPro::Batch.new(durable_batch_service)

      batch.add_job("batch-work", UUID.random.to_s, "payload")
      batch.add_job("batch-work", UUID.random.to_s, "payload")
      batch.add_job("batch-work", UUID.random.to_s, "payload")

      batch.total_jobs.should eq(3)
      batch.pending_jobs.should eq(3)
    end
  end

  describe JoobQPro::UniquenessMode do
    it "has UntilExecuting mode" do
      JoobQPro::UniquenessMode::UntilExecuting.should_not be_nil
    end

    it "has UntilExecuted mode" do
      JoobQPro::UniquenessMode::UntilExecuted.should_not be_nil
    end

    it "has WhileLocked mode" do
      JoobQPro::UniquenessMode::WhileLocked.should_not be_nil
    end
  end

  describe JoobQPro::UniqueEnqueueResult do
    it "has Enqueued result" do
      JoobQPro::UniqueEnqueueResult::Enqueued.should_not be_nil
    end

    it "has Duplicate result" do
      JoobQPro::UniqueEnqueueResult::Duplicate.should_not be_nil
    end

    it "has Error result" do
      JoobQPro::UniqueEnqueueResult::Error.should_not be_nil
    end
  end
end
