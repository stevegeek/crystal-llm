# Providers for specs, standing in for the real ones until they are ported.

# A provider that needs `spec_alpha_api_key` and lists whatever `listing` holds.
class SpecAlphaProvider < CrystalLLM::Provider
  class_property listing : Array(CrystalLLM::Model) | Exception = [] of CrystalLLM::Model

  def self.configuration_requirements : Array(String)
    ["spec_alpha_api_key"]
  end

  def self.display_name : String
    "Alpha"
  end

  def self.models_dev_provider_ids : Array(String)
    ["alpha", "alpha-agent"]
  end

  def api_base : String
    "http://127.0.0.1:9/v1"
  end

  def list_models : Array(CrystalLLM::Model)
    listing = self.class.listing
    raise listing if listing.is_a?(Exception)

    listing
  end
end

# A second remote provider, needing `spec_beta_api_key`.
class SpecBetaProvider < CrystalLLM::Provider
  class_property listing : Array(CrystalLLM::Model) = [] of CrystalLLM::Model

  def self.configuration_requirements : Array(String)
    ["spec_beta_api_key"]
  end

  def api_base : String
    "http://127.0.0.1:9/v1"
  end

  def list_models : Array(CrystalLLM::Model)
    self.class.listing
  end
end

# A locally hosted provider: needs `spec_local_api_base`, accepts any model id.
class SpecLocalProvider < CrystalLLM::Provider
  class_property listing : Array(CrystalLLM::Model) = [] of CrystalLLM::Model

  def self.configuration_requirements : Array(String)
    ["spec_local_api_base"]
  end

  def self.local? : Bool
    true
  end

  def api_base : String
    "http://127.0.0.1:9/v1"
  end

  def list_models : Array(CrystalLLM::Model)
    self.class.listing
  end
end

class CrystalLLM::Configuration
  nilable_string_option spec_alpha_api_key
  nilable_string_option spec_beta_api_key
  nilable_string_option spec_local_api_base
end

Spec.before_each do
  SpecAlphaProvider.listing = [] of CrystalLLM::Model
  SpecBetaProvider.listing = [] of CrystalLLM::Model
  SpecLocalProvider.listing = [] of CrystalLLM::Model
end

# A registry entry with just an identity.
def registry_model(id : String, provider : String, extra : String = "{}") : CrystalLLM::Model
  CrystalLLM::Model.new(json_hash(%({"id": #{id.to_json}, "name": #{id.to_json}, "provider": #{provider.to_json}}))
    .merge(json_hash(extra)))
end
