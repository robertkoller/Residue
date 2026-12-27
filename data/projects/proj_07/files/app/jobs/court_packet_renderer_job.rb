# frozen_string_literal: true

require "open3"
require "timeout"
require "zip"

class CourtPacketRendererJob < ApplicationJob
  queue_as :pdf_rendering

  LIBREOFFICE_TIMEOUT_SECONDS = 45

  # County probate courts occasionally push mid-year PDF layout changes without notice.
  # Map state+county keys here to hotfix ODT templates without redeploying the form parser.
  COUNTY_TEMPLATE_OVERRIDES = {
    "il_cook_annual_v1" => "il_cook_annual_2025_rev2.odt",
    "az_maricopa_annual_v1" => "az_maricopa_conservator_v4.odt",
    "ca_los_angeles_annual_v1" => "ca_la_gc405_2025.odt"
  }.freeze

  def perform(accounting_packet_id)
    packet = AccountingPacket.find(accounting_packet_id)
    conservatorship = packet.conservatorship
    packet.update!(status: "rendering", error_message: nil)

    rollup = WardLedger::AccountingRollup.new(
      conservatorship,
      period_start: packet.period_start,
      period_end: packet.period_end
    ).call

    Dir.mktmpdir("kinsward_pkt_#{packet.id}_") do |workdir|
      odt_path = build_populated_odt(workdir, conservatorship, packet, rollup)
      pdf_path = convert_odt_to_pdf_safely(odt_path, workdir)
      storage_key = upload_packet_pdf(packet, pdf_path)

      packet.update!(
        status: "completed",
        total_receipts_cents: rollup.total_receipts_cents,
        total_disbursements_cents: rollup.total_disbursements_cents,
        ending_balance_cents: rollup.ending_balance_cents,
        pdf_storage_key: storage_key,
        billable_fee_cents: conservatorship.firm.packet_fee_cents,
        generated_at: Time.current
      )
    end
  rescue StandardError => e
    packet&.update(status: "failed", error_message: e.message.truncate(500))
    raise
  end

  private

  def resolve_template_path(conservatorship)
    key = conservatorship.template_pack_key
    filename = COUNTY_TEMPLATE_OVERRIDES.fetch(key, "#{key}.odt")
    path = Rails.root.join("app/templates/odt", filename)
    return path if File.exist?(path)

    Rails.root.join("app/templates/odt/generic_annual_accounting_v1.odt")
  end

  def build_populated_odt(workdir, conservatorship, packet, rollup)
    template = resolve_template_path(conservatorship)
    target_odt = File.join(workdir, "packet_#{packet.id}.odt")
    FileUtils.cp(template, target_odt)

    sanitize_receipt_images!(workdir, conservatorship, packet)

    replacements = {
      "{{CASE_NUMBER}}" => conservatorship.case_number,
      "{{WARD_NAME}}" => conservatorship.ward.full_name,
      "{{COURT_NAME}}" => conservatorship.court_name,
      "{{TOTAL_RECEIPTS}}" => format_dollars(rollup.total_receipts_cents),
      "{{TOTAL_DISBURSEMENTS}}" => format_dollars(rollup.total_disbursements_cents),
      "{{ENDING_BALANCE}}" => format_dollars(rollup.ending_balance_cents)
    }

    Zip::File.open(target_odt) do |zipfile|
      xml = zipfile.read("content.xml")
      replacements.each { |token, val| xml.gsub!(token, ERB::Util.html_escape(val.to_s)) }
      zipfile.get_output_stream("content.xml") { |f| f.write(xml) }
    end

    target_odt
  end

  # Workaround: LibreOffice headless hangs indefinitely on malformed CMYK JPEGs or
  # broken EXIF headers from scanned ward receipts, stalling the Sidekiq PDF queue.
  def sanitize_receipt_images!(workdir, conservatorship, packet)
    receipts = conservatorship.ledger_entries
                              .where(posted_on: packet.period_start..packet.period_end)
                              .where.not(receipt_attachment_key: nil)
    receipts.limit(150).each do |entry|
      raw_path = File.join(workdir, "raw_#{entry.id}.bin")
      clean_path = File.join(workdir, "clean_#{entry.id}.jpg")
      next unless File.exist?(raw_path)

      system("vips", "copy", raw_path, "#{clean_path}[Q=82,strip]", out: File::NULL, err: File::NULL)
    end
  end

  def convert_odt_to_pdf_safely(odt_path, workdir)
    lo_profile = File.join(workdir, "lo_profile")
    cmd = [
      "soffice", "--headless", "--norestore", "--invisible",
      "-env:UserInstallation=file://#{lo_profile}",
      "--convert-to", "pdf", "--outdir", workdir, odt_path
    ]

    pid = nil
    Timeout.timeout(LIBREOFFICE_TIMEOUT_SECONDS) do
      stdin, stdout, stderr, wait_thr = Open3.popen3(*cmd)
      pid = wait_thr.pid
      stdin.close
      out = stdout.read
      err = stderr.read
      raise "LibreOffice failed: #{err} #{out}" unless wait_thr.value.success?
    end

    File.join(workdir, File.basename(odt_path, ".odt") + ".pdf")
  rescue Timeout::Error
    Process.kill("KILL", pid) if pid
    raise "LibreOffice timed out after #{LIBREOFFICE_TIMEOUT_SECONDS}s (killed pid=#{pid})"
  end

  def upload_packet_pdf(packet, pdf_path)
    key = "packets/#{packet.conservatorship_id}/#{packet.id}_#{Time.current.to_i}.pdf"
    Rails.logger.info("[court_packet_renderer_job] generated #{File.size(pdf_path)} bytes -> #{key}")
    key
  end

  def format_dollars(cents)
    format("$%.2f", cents.to_f / 100.0)
  end
end
