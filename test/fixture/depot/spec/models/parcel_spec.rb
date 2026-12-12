require "rails_helper"

RSpec.describe Parcel do
  it "counts only parcels with an existing compartment as assigned" do
    assigned = create(:parcel, compartment: create(:compartment))
    create(:parcel)
    create(:parcel, compartment_id: 999_999)

    expect(Parcel.assigned).to contain_exactly(assigned)
  end

  it "cannot hand over a parcel without a compartment" do
    allow(LockerApi).to receive(:revoke)
    [ create(:parcel, compartment_id: 999_999), create(:parcel) ].each do |parcel|
      expect { parcel.hand_over! }.to raise_error(ActiveRecord::RecordNotFound)
      expect(parcel.reload.collected_at).to be_nil
    end
    expect(LockerApi).not_to have_received(:revoke)
  end
end
