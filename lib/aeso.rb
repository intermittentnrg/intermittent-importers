require 'fastest_csv'
require 'fast_jsonparser'
require 'chronic'
require 'zip'
require 'faraday'

module Aeso
  class Base
    TZ = TZInfo::Timezone.get('America/Edmonton')
    def self.source_id
      "aeso"
    end

    PT_MAP = {
      "ENERGY STORAGE" => :battery,
      "GAS" => :fossil_gas,
      "COGENERATION" => :fossil_gas,
      "COMBINED CYCLE" => :fossil_gas,
      "GAS FIRED STEAM" => :fossil_gas,
      "SIMPLE CYCLE" => :fossil_gas,
      "COAL" => :fossil_hard_coal
    }
  end

  class Generation < Base
    include SemanticLogger::Loggable

    def self.cli(args)
      if args.empty?
        self.refresh
      else
        args.each do |file|
          self.new.add_file(file).done!
        end
      end
    end

    MAX_RUNTIME = 15.minutes.to_i
    QUEUE_URL = ENV['AESO_QUEUE_URL']
    QUEUE_REGION = 'us-east-2'
    include AwsSqs

    def initialize
      super
      @r_load = {}
      @r_gen = {}
      @r_tran = {}
      @r_unit = {}
      @dups = Set.new
    end

    def add_file path
      add_buffer(File.read(path))

      self
    end

    def add_buffer body
      unless body.start_with? 'Current Supply Demand Report'
        logger.error("Failed processing #{body}")
        return
      end
      chunks = body.split("\r\n\r\n")

      time = Time.strptime(chunks[1].strip, '"Last Update : %B %d, %Y %H:%M"')
      time = TZ.local_to_utc(time)
      if @dups.include? time
        logger.warn "Skipping duplicate in batch #{time}"
        return
      end
      @dups << time

      @from = [time, @from].compact.min
      @to = [time + 1.minute, @to].compact.max

      # summary
      csv = FastestCSV.parse(chunks[2])
      raise unless csv[2][0] == 'Alberta Internal Load (AIL)'
      value = csv[2][1].to_f*1000
      @r_load[time] = {time:, country: 'CA-AB', value:}

      csv = FastestCSV.parse(chunks[3])
      csv.each do |row|
        production_type = PT_MAP[row[0]] || row[0].downcase.gsub(/ /, '_')
        next if production_type == 'total'
        value = row[2].to_f*1000

        k = [time, production_type]
        @r_gen[k] ||= {
          time:,
          country: 'CA-AB',
          production_type: production_type,
          value: 0
        }
        @r_gen[k][:value] += value
      end

      #transmission
      csv = FastestCSV.parse(chunks[4])
      csv.each do |row|
        next if row[0] == 'TOTAL'

        #0: PATH
        #1: ACTUAL FLOW
        value = -row[1].to_f*1000
        @r_tran[time] = {time:, from_area: 'CA-AB', to_area: row[0], value:}
      end

      #units
      process_units(time, :fossil_gas, chunks[5])
      process_units(time, :hydro, chunks[6])
      process_units(time, :battery, chunks[7])
      process_units(time, :solar, chunks[8])
      process_units(time, :wind, chunks[9])
      process_units(time, :other, chunks[10])
      process_units(time, :dual_fuel, chunks[11])
      process_units(time, :fossil_coal, chunks[12])
    end

    def process_units time, production_type, chunk
      return if chunk.blank?
      csv = FastestCSV.parse chunk
      csv.each do |row|
        next if row.length == 1
        next if row[0] == 'ASSET'

        #0: ASSET
        unit = row[0]
        unit.sub! /.*\((.*)\).*/, '\1'
        #1: MC - Maximum Capability
        #2: TNG - Total Net Generation
        value = row[2].to_f*1000
        #3: DCR - Dispatched (and Accepted) Contingency Reserve
        k = [time, unit]
        @r_unit[k] = {time:, country: 'CA-AB', production_type:, unit:, value:}
      end
    end

    def done!
      Out::Load.run(@r_load.values, @from, @to, self.class.source_id)
      Out::Generation.run(@r_gen.values, @from, @to, self.class.source_id)
      Out::Transmission.run(@r_tran.values, @from, @to, self.class.source_id)
      Out::Unit.run(@r_unit.values, @from, @to, self.class.source_id)
    end
  end

  class GenerationHistory < Base
    include SemanticLogger::Loggable

    def self.cli(args)
      args.each do |file|
        self.new.add_file(file).done!
      end
    end

    # Column is labelled MST, which AESO reports year-round (no daylight saving).
    TZ_MST = TZInfo::Timezone.get('Etc/GMT+7')

    def initialize
      super
      @r = []
      @r_cap = []
    end

    def add_file(path)
      if path =~ /\.zip$/
        Zip::InputStream.open(path) do |zip|
          while entry = zip.get_next_entry
            add_buffer(zip.read)
          end
        end
      else
        add_buffer(File.read(path))
      end
      self
    end

    def add_buffer(body)
      csv = FastestCSV.parse(body, row_sep: "\r\n")
      country = 'CA-AB'
      csv.shift # Skip header
      csv.each do |row|
        #0: Date (MST)
        time = Time.strptime(row[0], '%Y-%m-%d %H:%M')
        time = TZ_MST.local_to_utc(time)
        #1: Date (MPT)
        #2: Asset Short Name
        unit = row[2]
        #3: Asset Name
        #4: Asset Grouping
        #5: Volume
        value = (row[5].to_f*1000).round
        #6: Maximum Capability
        cap = (row[6].to_f*1000).round
        #7: System Capability
        #8: Fuel Type
        production_type = PT_MAP[row[8]] || row[8].downcase.gsub(/ /, '_')
        #9: Sub Fuel Type
        #10: Planning Area
        #11: Region
        @r << {time:, country:, production_type:, unit:, value:}
        @r_cap << {time:, country:, production_type:, unit:, value: cap}
      end

      self
    end

    def done!
      from = @r.first[:time]
      to = @r.last[:time]

      ::Out::Unit.run(@r, from, to, self.class.source_id)
      ::Out::UnitCapacity.run(@r_cap, from, to, self.class.source_id)
    end
  end

  class Price < Base
    include SemanticLogger::Loggable

    URL = 'https://apimgw.aeso.ca/public/poolprice-api/v1.1/price/poolPrice'

    def self.cli args
      if args.length == 0 || args.length > 2
        $stderr.puts "#{$0}: <from> [to]"
        exit
      end
      from = Chronic.parse(args[0]).to_date
      to = Chronic.parse(args[1]).to_date if args[1]

      self.new.add_date_range(from, to).done!
    end

    def self.each
      from = ::Price.joins(:area).where(areas: {source: self.source_id, code: 'CA-AB'}).where("time > ?", 2.month.ago).pluck(Arel.sql("LAST(time, time)")).first
      return unless from
      from = TZ.utc_to_local(from).to_date
      to = Time.now.in_time_zone(TZ).to_date

      self.new.add_date_range(from, to).done!
    end

    def initialize
      @r = []
    end

    def add_date_range(from, to)
      res = logger.benchmark_info("#{URL} #{from} #{to}") do
        Faraday.get(URL, startDate: from.strftime('%Y-%m-%d'), endDate: to.strftime('%Y-%m-%d')) do |req|
          req.headers['Api-Key'] = ENV['AESO_PRIMARY_KEY']
        end
      end

      add_buffer(res.body)
    end

    def add_file path
      add_buffer(File.read(path))
    end

    def add_buffer body
      json = FastJsonparser.parse(body, symbolize_keys: false)
      raise json['message'] if json['message']
      unless json['return'] && json['return']['Pool Price Report'].present?
        require 'pry' ; binding.pry
      end

      json['return']['Pool Price Report'].each do |row|
        next if row['pool_price'].blank?
        time = Time.strptime(row['begin_datetime_utc'], '%Y-%m-%d %H:%M')
        value = row['pool_price'].to_f*100
        @r << {time:, country: 'CA-AB', value:}
      end

      self
    end

    def done!
      return if @r.empty?

      from = @r.first[:time]
      to = @r.last[:time]
      Out::Price.run(@r, from, to, self.class.source_id)
    end
  end
end
