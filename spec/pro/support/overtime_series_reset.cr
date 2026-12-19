# Spec-only reset: the OvertimeSeries singleton has no reset of its own.
class JoobQPro::OvertimeSeries
  def self.reset_instance_for_spec : Nil
    @@instance = nil
  end
end
