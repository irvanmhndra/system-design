# Storage is charged to the drive's owner, whoever uploads. Every version
# counts at its full size: dedup is our saving, and a bill that depends on what
# strangers have stored would be impossible to explain (and would leak it).
module Quota
  # Check and add in one statement, so two uploads can't both squeeze into the
  # last free megabyte.
  def self.charge!(user_id, bytes)
    charged = User.where(id: user_id).where("used_bytes + ? <= quota_bytes", bytes)
                  .update_all([ "used_bytes = used_bytes + ?", bytes ])
    raise exceeded if charged.zero?
  end

  def self.refund!(user_id, bytes)
    User.where(id: user_id).update_all([ "used_bytes = used_bytes - ?", bytes ])
  end

  # Early answer before anyone uploads gigabytes. charge! has the final word.
  def self.precheck!(user_id, bytes)
    raise exceeded unless User.where(id: user_id).where("used_bytes + ? <= quota_bytes", bytes).exists?
  end

  def self.exceeded = AppError.new("quota_exceeded", "the owner's storage is full", :insufficient_storage)
end
