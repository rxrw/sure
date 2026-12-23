require "test_helper"

class FinverseInitialSyncJobTest < ActiveJob::TestCase
  setup do
    @item = families(:dylan_family).finverse_items.create!(login_identity_id: "finverse-test", name: "Test bank",
      access_token: "test-token", refresh_token: "test-refresh", token_expires_at: 1.hour.from_now)
    @provider = mock
    @item.stubs(:provider).returns(@provider)
    FinverseItem.stubs(:available?).returns(true)
  end

  test "rechecks an authorized bank while its data is being collected" do
    @provider.expects(:identity).with("test-token").returns("status" => "CONNECTION_COMPLETE")
    @item.expects(:sync_later).never

    assert_enqueued_with(job: FinverseInitialSyncJob, args: [ @item, { attempts_remaining: 1 } ]) do
      FinverseInitialSyncJob.perform_now(@item, attempts_remaining: 2)
    end
  end

  test "hands ready data over to the usual Sure sync" do
    @provider.expects(:identity).with("test-token").returns(
      "status" => "DATA_RETRIEVAL_COMPLETE", "last_success" => Time.current.iso8601
    )

    assert_enqueued_jobs 1, only: SyncJob do
      FinverseInitialSyncJob.perform_now(@item)
    end
  end
end
