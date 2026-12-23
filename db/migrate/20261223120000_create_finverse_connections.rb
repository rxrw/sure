class CreateFinverseConnections < ActiveRecord::Migration[8.1]
  def change
    create_table :finverse_items, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, foreign_key: true
      t.string :login_identity_id, null: false, index: { unique: true }
      t.string :institution_id
      t.string :name, null: false
      t.text :access_token, null: false
      t.text :refresh_token, null: false
      t.datetime :token_expires_at, null: false
      t.string :status, null: false, default: "good"
      t.boolean :pending_account_setup, null: false, default: false
      t.timestamps
    end

    create_table :finverse_accounts, id: :uuid do |t|
      t.references :finverse_item, type: :uuid, null: false, foreign_key: true
      t.string :account_id, null: false
      t.string :name, null: false
      t.string :currency, null: false, limit: 3
      t.decimal :current_balance, precision: 19, scale: 4
      t.date :sync_start_date
      t.datetime :last_imported_snapshot_at
      t.timestamps
      t.index [ :finverse_item_id, :account_id ], unique: true
    end
  end
end
