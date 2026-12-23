class AddAccountableTypeToFinverseAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :finverse_accounts, :accountable_type, :string, default: "Depository", null: false
  end
end
