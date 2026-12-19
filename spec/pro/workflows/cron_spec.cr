require "../spec_helper"

include JoobQPro::Workflows

private def ms(year, month, day, hour = 0, minute = 0, second = 0, zone = "UTC") : Int64
  Time.local(year, month, day, hour, minute, second, location: Time::Location.load(zone)).to_unix_ms
end

private def runs(expression : String, from : Int64, count : Int32, zone = "UTC") : Array(Int64)
  cron = CronExpression.parse(expression)
  location = Time::Location.load(zone)
  cursor = from
  Array(Int64).new(count) { cursor = cron.next_after(cursor, location).not_nil! }
end

private def utc(millis : Int64) : String
  Time.unix_ms(millis).to_s("%F %H:%M")
end

describe CronExpression do
  it "finds the next time for steps, lists, ranges and names" do
    runs("*/15 * * * *", ms(2026, 5, 1, 10, 7), 3).map { |t| utc(t) }.should eq(["2026-05-01 10:15", "2026-05-01 10:30", "2026-05-01 10:45"])
    runs("0 9 * * mon-fri", ms(2026, 5, 1, 10), 3).map { |t| utc(t) }.should eq(["2026-05-04 09:00", "2026-05-05 09:00", "2026-05-06 09:00"]) # May 1 2026 is a Friday
    runs("5,35 8-9 1 jan,jul *", ms(2026, 1, 1, 8, 6), 3).map { |t| utc(t) }.should eq(["2026-01-01 08:35", "2026-01-01 09:05", "2026-01-01 09:35"])
    runs("0-30/10 12 * * 0", ms(2026, 5, 1), 2).map { |t| utc(t) }.should eq(["2026-05-03 12:00", "2026-05-03 12:10"])
  end

  it "is strictly after the given instant" do
    cron = CronExpression.parse("0 * * * *")
    cron.next_after(ms(2026, 5, 1, 10)).should eq(ms(2026, 5, 1, 11))
    cron.next_after(ms(2026, 5, 1, 10) - 1).should eq(ms(2026, 5, 1, 10))
  end

  it "understands the macros" do
    CronExpression.parse("@daily").next_after(ms(2026, 5, 1, 10)).should eq(ms(2026, 5, 2))
    CronExpression.parse("@hourly").next_after(ms(2026, 5, 1, 10, 30)).should eq(ms(2026, 5, 1, 11))
    CronExpression.parse("@weekly").next_after(ms(2026, 5, 1)).should eq(ms(2026, 5, 3)) # Sunday
    CronExpression.parse("@monthly").next_after(ms(2026, 5, 1)).should eq(ms(2026, 6, 1))
    CronExpression.parse("@yearly").next_after(ms(2026, 5, 1)).should eq(ms(2027, 1, 1))
  end

  it "matches a day when either the day of month or the day of week matches, if both are restricted" do
    runs("0 0 13 * fri", ms(2026, 5, 1), 3).map { |t| utc(t) }.should eq(["2026-05-08 00:00", "2026-05-13 00:00", "2026-05-15 00:00"])
  end

  it "knows leap days and gives up on impossible dates" do
    CronExpression.parse("0 0 29 2 *").next_after(ms(2026, 5, 1)).should eq(ms(2028, 2, 29))
    CronExpression.parse("0 0 30 2 *").next_after(ms(2026, 5, 1)).should be_nil
  end

  it "rejects what it cannot read" do
    ["", "* * * *", "60 * * * *", "* 24 * * *", "* * 0 * *", "* * * 13 *", "*/0 * * * *", "a * * * *", "5-1 * * * *"].each do |bad|
      expect_raises(CronError) { CronExpression.parse(bad) }
    end
  end

  it "reads wall-clock times in the schedule's zone" do
    runs("0 9 * * *", ms(2026, 5, 1), 2, "Asia/Kolkata").map { |t| utc(t) }.should eq(["2026-05-01 03:30", "2026-05-02 03:30"])
    runs("0 9 * * *", ms(2026, 1, 15), 1, "America/New_York").map { |t| utc(t) }.should eq(["2026-01-15 14:00"]) # EST
    runs("0 9 * * *", ms(2026, 7, 15), 1, "America/New_York").map { |t| utc(t) }.should eq(["2026-07-15 13:00"]) # EDT
  end

  describe "daylight saving" do
    it "keeps a daily 09:00 at 09:00 local across both changes" do
      zone = "America/New_York"
      runs("0 9 * * *", ms(2026, 3, 6, 12, zone: zone), 4, zone).map { |t| utc(t) }
        .should eq(["2026-03-07 14:00", "2026-03-08 13:00", "2026-03-09 13:00", "2026-03-10 13:00"]) # EST then EDT
      runs("0 9 * * *", ms(2026, 10, 30, 12, zone: zone), 4, zone).map { |t| utc(t) }
        .should eq(["2026-10-31 13:00", "2026-11-01 14:00", "2026-11-02 14:00", "2026-11-03 14:00"])
    end

    it "runs a time that does not exist once, shifted by the gap" do
      zone = "America/New_York" # 2026-03-08: 02:00 EST jumps to 03:00 EDT
      times = runs("30 2 * * *", ms(2026, 3, 7, 12, zone: zone), 3, zone)
      times.map { |t| utc(t) }.should eq(["2026-03-08 07:30", "2026-03-09 06:30", "2026-03-10 06:30"]) # 03:30 EDT on the 8th
      Time.unix_ms(times[0]).in(Time::Location.load(zone)).to_s("%H:%M").should eq("03:30")
      runs("0,30 2 * * *", ms(2026, 3, 7, 12, zone: zone), 3, zone).map { |t| utc(t) }.first(2).should eq(["2026-03-08 07:00", "2026-03-08 07:30"])
    end

    it "runs a time that happens twice once, on its first occurrence" do
      zone = "America/New_York" # 2026-11-01: 02:00 EDT falls back to 01:00 EST
      runs("30 1 * * *", ms(2026, 10, 31, 12, zone: zone), 3, zone).map { |t| utc(t) }
        .should eq(["2026-11-01 05:30", "2026-11-02 06:30", "2026-11-03 06:30"]) # 01:30 EDT, then 01:30 EST next day
    end

    it "keeps an every-30-minutes rhythm through a change in either direction" do
      zone = "America/New_York"
      [ms(2026, 11, 1, 0, zone: zone) - 1, ms(2026, 3, 8, 0, zone: zone) - 1].each do |from|
        times = runs("*/30 * * * *", from, 12, zone)
        times.each_cons(2) { |(a, b)| (b - a).should eq(30 * 60 * 1000) }
      end
      # fall back repeats the 01:00 and 01:30 wall times
      runs("*/30 * * * *", ms(2026, 11, 1, 0, zone: zone) - 1, 6, zone).map { |t| utc(t) }
        .should eq(["2026-11-01 04:00", "2026-11-01 04:30", "2026-11-01 05:00", "2026-11-01 05:30", "2026-11-01 06:00", "2026-11-01 06:30"])
    end

    it "does not run an hourly job twice in the repeated hour or lose it in the gap" do
      zone = "Europe/London" # 2026-03-29 01:00 GMT -> 02:00 BST; 2026-10-25 02:00 BST -> 01:00 GMT
      runs("0 * * * *", ms(2026, 3, 28, 23, 30, zone: zone), 4, zone).map { |t| utc(t) }
        .should eq(["2026-03-29 00:00", "2026-03-29 01:00", "2026-03-29 02:00", "2026-03-29 03:00"])
      runs("0 * * * *", ms(2026, 10, 24, 23, 30, zone: zone), 5, zone).map { |t| utc(t) }
        .should eq(["2026-10-24 23:00", "2026-10-25 00:00", "2026-10-25 01:00", "2026-10-25 02:00", "2026-10-25 03:00"])
    end
  end
end
