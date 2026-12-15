# frozen_string_literal: true

require "mechanize"

module DataLoader
  class Debates
    # How many days, ending yesterday, the daily load rechecks. A sitting day whose
    # XML was not published at 09:15, or whose load raised, stays inside this window
    # for later runs. See https://github.com/openaustralia/theyvoteforyou/issues/1820
    DAILY_LOOKBACK_DAYS = 28

    # from_date - Date to parse from (just specify this date if you only want one )
    # to_date - A single date
    def self.load!(from_date, to_date = nil)
      each_house_day(from_date, to_date) do |house, date, agent|
        xml_document = fetch_xml_document(house, date, agent: agent)
        next unless xml_document

        save_house_day(house, date, xml_document)
      end
    end

    # Load house-days in the range whose XML lists more divisions than the database.
    # A house-day with the same number, or more, is left alone: reloading it would
    # rewrite votes already stored, and would not remove divisions the XML no longer
    # has. One house-day that raises is reported and skipped; the first error is
    # re-raised after the rest of the range, so a later sitting day is still loaded.
    def self.load_missing!(from_date, to_date = nil)
      errors = []

      each_house_day(from_date, to_date) do |house, date, agent|
        xml_document = fetch_xml_document(house, date, agent: agent)
        next unless xml_document

        debates = DebatesXml.new(xml_document, house)
        division_count = debates.divisions.count
        next if division_count.zero?

        existing_count = Division.where(date: date, house: house).count
        next if existing_count >= division_count

        Rails.logger.info "Loading missing divisions for #{house} on #{date}: #{existing_count} in the database, #{division_count} in the XML"
        save_house_day(house, date, xml_document, debates: debates)
      rescue StandardError => e
        Rails.logger.error "Failed to load divisions for #{house} on #{date}: #{e.class}: #{e.message}"
        Sentry.capture_exception(e) if defined?(Sentry) && Sentry.initialized?
        errors << e
      end

      raise errors.first if errors.any?
    end

    # Yesterday and the preceding lookback, as dates in the application time zone
    # (Sydney). A run just after midnight UTC is still yesterday in Australia.
    def self.daily_range(today: Time.zone.today)
      yesterday = today - 1
      (yesterday - (DAILY_LOOKBACK_DAYS - 1))..yesterday
    end

    # The ParlParse-format XML URL for one house's debates on one sitting day.
    def self.xml_url(house, date)
      "#{Rails.configuration.xml_data_base_url}scrapedxml/#{house}_debates/#{date}.xml"
    end

    # Fetches and parses one house's Hansard XML for one sitting day. Returns nil (after
    # logging) when the source has no XML for that day, which is the normal outcome for
    # weekends and other non-sitting days, not a failure.
    #
    # Also used by DivisionSummaryPipeline::ContextBuilder (app/services/division_summary_
    # pipeline/context/context_builder.rb) to fetch wider debate context for the AI division summary
    # feature, so this stays the one place that knows the source URL and fetch mechanics -
    # see app/services/division_summary_pipeline/ARCHITECTURE.md for why that matters.
    #
    # agent - A Mechanize agent to reuse, so a run of many fetches (see .load! and
    #   .load_missing!) shares its connections. A one-off fetch can leave it out.
    def self.fetch_xml_document(house, date, agent: Mechanize.new)
      url = xml_url(house, date)
      Sentry.with_child_span(op: "http.client", description: "Fetch #{house} debates XML for #{date}") do |span|
        span&.set_data("http.url", url)
        Nokogiri::XML(agent.get(url).body)
      end
    rescue Mechanize::ResponseCodeError => e
      raise e if e.response_code != "404"

      Sentry::Metrics.count("data_load.divisions.xml_missing", attributes: { house: house })
      Rails.logger.info "No XML file found for #{house} on #{date} at #{url}"
      nil
    end

    def self.each_house_day(from_date, to_date)
      agent = Mechanize.new
      (from_date..(to_date || from_date)).each do |date|
        House.australian.each do |house|
          yield house, date, agent
        end
      end
    end

    def self.save_house_day(house, date, xml_document, debates: nil)
      existing_divisions = Division.where(date: date, house: house)

      debates ||= DebatesXml.new(xml_document, house)
      Rails.logger.info "No debates found in XML for #{house} on #{date}" if debates.divisions.empty?

      if existing_divisions && existing_divisions.count != debates.divisions.count
        Rails.logger.warn "Division reload mismatch! #{house} #{date}: #{existing_divisions.count} divisions in the database and #{debates.divisions.count} in the XML"
        Sentry::Metrics.count("data_load.divisions.mismatch", attributes: { house: house })
      end

      debates.divisions.each do |d|
        Rails.logger.info "Saving division: #{d.house} #{d.date} #{d.number}"
        Sentry.with_child_span(op: "task", description: "Save division #{d.house} #{d.date} #{d.number}") do |span|
          span&.set_data(:votes_count, d.votes.count)
          ActiveRecord::Base.transaction do
            bills = d.bills.map do |bill_hash|
              bill = Bill.find_or_initialize_by(official_id: bill_hash[:id])
              bill.update!(url: bill_hash[:url], title: bill_hash[:title])
              bill
            end

            division = Division.find_or_initialize_by(date: d.date, number: d.number, house: d.house)
            division.update!(name: d.name,
                             source_url: d.source_url,
                             debate_url: d.debate_url,
                             debate_gid: d.debate_gid,
                             motion: d.motion,
                             clock_time: d.clock_time,
                             proof: debates.proof,
                             bills: bills)

            division.votes.delete_all(:delete_all)
            d.votes.each do |gid, vote|
              member = Member.find_by(gid: gid)
              raise "Couldn't find member by gid #{gid}" if member.nil?

              Vote.create!(division: division, member: member, vote: vote[0], teller: vote[1])
            end

            # Build the caches the division pages read from before we commit, so
            # the division is never visible without them. Whips first - the
            # rebellion counts in DivisionInfo are derived from them.
            Whip.update_divisions!(division.id)
            DivisionInfo.update_divisions!(division.id)
          end
        end
        Sentry::Metrics.count("data_load.divisions.loaded", attributes: { house: house })
      end
    end
    private_class_method :each_house_day, :save_house_day
  end
end
