module JoobQPro::Workflows
  class CronError < ArgumentError; end

  # A five-field cron expression (minute hour day-of-month month day-of-week) evaluated in a time zone.
  #
  # Fields take `*`, numbers, names (`jan`, `mon`), ranges (`1-5`), lists (`1,15`) and steps (`*/10`, `0-30/5`);
  # day-of-week 0 and 7 are Sunday; `@yearly @monthly @weekly @daily @hourly` work. When both day-of-month and
  # day-of-week are restricted a day matches if either does (as in Vixie cron).
  #
  # Daylight saving, in the schedule's own zone:
  # * A wall-clock time that does not exist (spring forward) runs once, shifted forward by the length of the gap
  #   (02:30 becomes 03:30), unless the hour field is `*` or a step, in which case those times are skipped
  #   (an hourly job does not run twice).
  # * A wall-clock time that happens twice (fall back) runs once, on its first occurrence, unless the hour field is
  #   `*` or a step, in which case it runs on both (a job every 15 minutes keeps its rhythm).
  class CronExpression
    MACROS = {"@yearly" => "0 0 1 1 *", "@annually" => "0 0 1 1 *", "@monthly" => "0 0 1 * *", "@weekly" => "0 0 * * 0",
              "@daily" => "0 0 * * *", "@midnight" => "0 0 * * *", "@hourly" => "0 * * * *"}
    MONTHS       = %w[jan feb mar apr may jun jul aug sep oct nov dec]
    WEEKDAYS     = %w[sun mon tue wed thu fri sat]
    HORIZON_DAYS = 366 * 8

    getter source : String
    @minutes : Set(Int32)
    @hours : Set(Int32)
    @days : Set(Int32)
    @months : Set(Int32)
    @weekdays : Set(Int32)
    @minute_list : Array(Int32)
    @hour_list : Array(Int32)
    @day_any : Bool
    @weekday_any : Bool
    @hour_any : Bool

    def self.parse(text : String) : CronExpression
      new(text)
    end

    def initialize(text : String)
      @source = text.strip
      fields = (MACROS[@source.downcase]? || @source).split
      raise CronError.new("cron expression needs 5 fields (minute hour day month weekday): #{text.inspect}") unless fields.size == 5

      @minutes = field(fields[0], 0, 59, "minute")
      @hours = field(fields[1], 0, 23, "hour")
      @days = field(fields[2], 1, 31, "day of month")
      @months = field(fields[3], 1, 12, "month", MONTHS, 1)
      @weekdays = field(fields[4], 0, 7, "day of week", WEEKDAYS, 0).map { |d| d % 7 }.to_set
      @day_any = fields[2].starts_with?('*')
      @weekday_any = fields[4].starts_with?('*')
      @hour_any = fields[1].starts_with?('*') # `*` or `*/n`: repeats through a repeated hour
      @minute_list = @minutes.to_a.sort!
      @hour_list = @hours.to_a.sort!
    end

    # The first run strictly after `after` (epoch ms) in `location`, or nil if there is none within eight years
    # (an impossible date such as February 30).
    def next_after(after : Int64, location : Time::Location = Time::Location::UTC) : Int64?
      start = Time.unix_ms(after).in(location)
      day = Time.utc(start.year, start.month, start.day) - 1.day
      best = nil.as(Int64?)
      stop_after = nil.as(Int64?) # one more day is looked at once something is found, for zones that change at midnight

      HORIZON_DAYS.times do
        if matches_day?(day)
          found = candidates(day, location, after).min?
          best = found if found && (best.nil? || found < best)
        end
        if best
          stop_after ||= day.to_unix
          break if day.to_unix > stop_after
        end
        day += 1.day
      end
      best
    end

    private def matches_day?(day : Time) : Bool
      return false unless @months.includes?(day.month)

      by_day = @days.includes?(day.day)
      by_weekday = @weekdays.includes?(day.day_of_week.value % 7)
      if !@day_any && !@weekday_any
        by_day || by_weekday
      else
        (@day_any || by_day) && (@weekday_any || by_weekday)
      end
    end

    # Every run (epoch ms, after `after`) whose wall-clock date is `day` (a UTC midnight standing for a calendar date).
    private def candidates(day : Time, location : Time::Location, after : Int64) : Array(Int64)
      midnight = day.to_unix
      before = location.lookup(Time.unix(midnight - 86_400)).offset
      later = location.lookup(Time.unix(midnight + 2 * 86_400)).offset
      offsets = before == later ? [before] : [before, later]
      result = [] of Int64

      @hour_list.each do |hour|
        @minute_list.each do |minute|
          wall = midnight + hour * 3600 + minute * 60
          valid = offsets.compact_map do |offset|
            instant = wall - offset
            instant * 1000 if location.lookup(Time.unix(instant)).offset == offset
          end
          if valid.empty?
            next if @hour_any # the hour does not exist today: skip it

            valid = [(wall - before) * 1000_i64]
          elsif valid.size > 1 && !@hour_any
            valid = [valid.min]
          end
          valid.each { |instant| result << instant if instant > after }
        end
      end
      result
    end

    private def field(text : String, low : Int32, high : Int32, label : String, names : Array(String)? = nil, name_base : Int32 = 0) : Set(Int32)
      values = Set(Int32).new
      text.split(',').each do |part|
        range, _, step_text = part.partition('/')
        raise CronError.new("missing step in #{label}: #{part.inspect}") if part.ends_with?('/')
        step = step_text.empty? ? 1 : (step_text.to_i? || raise CronError.new("bad step in #{label}: #{part.inspect}"))
        raise CronError.new("step must be positive in #{label}: #{part.inspect}") if step < 1

        first, last = if range == "*"
                        {low, high}
                      elsif range.includes?('-')
                        from, to = range.split('-', 2)
                        {number(from, label, names, name_base), number(to, label, names, name_base)}
                      else
                        value = number(range, label, names, name_base)
                        {value, step_text.empty? ? value : high}
                      end
        raise CronError.new("#{label} out of range (#{low}-#{high}): #{part.inspect}") if first < low || last > high || first > last

        first.step(to: last, by: step) { |v| values << v }
      end
      values
    end

    private def number(text : String, label : String, names : Array(String)?, name_base : Int32) : Int32
      if names && (index = names.index(text.downcase))
        return index + name_base
      end
      text.to_i? || raise CronError.new("bad #{label}: #{text.inspect}")
    end
  end
end
