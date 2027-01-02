import 'dart:convert';
// ignore: avoid_web_libraries_in_flutter
import 'dart:html' as html;
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import '../../../core/format/time_format.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/search/text_search.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/notifications/alert_chime.dart';
import '../../../core/notifications/floating_alert_preview.dart';
import '../../../core/notifications/floating_alerts_model.dart';
import '../../../core/layout/main_layout.dart';
import '../../auth/auth_controller.dart';
import '../widgets/signature_stamp_settings.dart';
import '../widgets/erp_look.dart';
import '../widgets/remarks_field.dart';
import '../widgets/company_logo_settings.dart';
import '../widgets/org_beneficiaries_panel.dart';
import 'notification_rules_screen.dart';
import '../../../core/utils/friendly_error.dart';
import 'collection_approval.dart';
import '../services/voucher_prefix.dart';

/// An optional numeric parameter attached to a toggle. Shown (and saved) only
/// while the parent toggle is ON. Stored in `app_config` as a string.
class _NumberField {
  final String key; // app_config key, e.g. 'org.aging_alert_days'
  final String label; // e.g. 'Aging threshold'
  final int defaultValue;
  final String suffix; // e.g. 'days'
  final bool decimal; // allow e.g. 12.5 (rates)
  const _NumberField(this.key, this.label, this.defaultValue,
      {this.suffix = '', this.decimal = false});
}

/// An optional free-text parameter attached to a toggle (e.g. a recipient
/// email list). Shown (and saved) only while the parent toggle is ON. Stored
/// in `app_config` as a string.
class _TextSetting {
  final String key; // app_config key
  final String label;
  final String hint;
  const _TextSetting(this.key, this.label, {this.hint = ''});
}

/// An optional branch selector attached to a toggle (e.g. "which branch's
/// stock to compare"). Shown (and saved) only while the parent toggle is ON.
/// Stored in `app_config` as the branch id string, or 'all' for all branches.
class _BranchField {
  final String key; // app_config key, e.g. 'org.po_fg_branch_id'
  final String label;
  const _BranchField(this.key, this.label);
}

/// An optional USER multi-select attached to a toggle (e.g. "which users may
/// edit prices"). Shown (and saved) only while the parent toggle is ON.
/// Stored in `app_config` as a comma-separated list of user ids.
class _UsersField {
  final String key; // app_config key, e.g. 'org.sri_price_edit_users'
  final String label;
  final bool accounts; // pick chart-of-accounts entries instead of users
  final List<String>? roles; // only users with these roles (null = everyone)
  final String? emptyText; // shown when nobody is picked (default: nobody can edit)
  const _UsersField(this.key, this.label, {this.accounts = false, this.roles, this.emptyText});
}

/// An optional one-of-several choice attached to a toggle (e.g. Off /
/// Optional / Mandatory). Shown (and saved) only while the parent toggle is ON.
class _ChoiceField {
  final String key;
  final String label;
  final List<(String, String)> options; // (stored value, label)
  final String defaultValue;
  const _ChoiceField(this.key, this.label, this.options, this.defaultValue);
}

/// Definition of a single org-level admin toggle.
/// To add a new setting, append one entry to [_toggles] below — the screen
/// renders, loads, and persists it automatically. Boolean values are stored in
/// `app_config` as 'true'/'false' under [key] (org-scoped, branch_id NULL),
/// matching the existing app_config convention.
class _AdminToggle {
  final String key;
  final String title;
  final String subtitle;
  final _NumberField? number; // optional numeric companion
  final _TextSetting? text; // optional free-text companion
  final List<_TextSetting> moreTexts; // further free-text companions
  final _BranchField? branch; // optional branch-picker companion
  final _UsersField? users; // optional user multi-select companion
  final _ChoiceField? choice; // optional one-of-several companion
  final List<_ChoiceField> moreChoices; // further one-of-several companions
  final bool defaultOn; // value used when no app_config row exists yet
  final bool companionWhenOff; // show the companion fields even while OFF
  const _AdminToggle(this.key, this.title, this.subtitle,
      {this.number, this.text, this.moreTexts = const [], this.branch, this.users, this.choice, this.moreChoices = const [], this.defaultOn = false,
      this.companionWhenOff = false});
}

const List<_AdminToggle> _toggles = [
  _AdminToggle(
    'org.retailer_info_enabled',
    'Retailer app: Information section',
    'Shows an information / instructions card on the retailer app home screen — '
        'use it for notices like ordering cutoff times, holidays, or a contact number.',
    text: _TextSetting('org.retailer_info_text', 'Information text',
        hint: 'e.g. Orders placed after 5 PM are dispatched the next day.'),
  ),
  _AdminToggle(
    'org.credit_limit_alert',
    'Credit limit alert on Delivery Order',
    'When a Delivery Order is created for a customer whose outstanding balance '
        'exceeds their credit limit, show an alert with the limit details. '
        'The user can override and proceed.',
  ),
  _AdminToggle(
    'org.aging_alert',
    'Overdue aging alert on Delivery Order',
    'When a Delivery Order is created for a customer with outstanding invoices '
        'aged at or beyond the threshold below, show an alert. The user can '
        'override and proceed. If both this and the credit limit are exceeded, '
        'the popup lists both.',
    number: _NumberField('org.aging_alert_days', 'Aging threshold', 60,
        suffix: 'days'),
  ),

  _AdminToggle(
    'org.modern_look',
    'Modern look: Sales Orders, Delivery Orders, Sales Invoices',
    'Gives these three screens a newer design (rounded cards, softer colours, pill-shaped status tags). '
        'Only the appearance changes, nothing else. Turn it off at any time to go back to the Classic look. '
        'Also available from the gear icon on each of these screens.',
  ),

  // ─── Add more org-level toggles here ─────────────────────────────────────
  _AdminToggle(
    'org.quotation_custom_company',
    'Custom company name on quotations',
    'When ON, quotations can print a custom company name (set below) in the '
        'header instead of the real organization name. The quotation print menu '
        'gets a "Show custom company name" toggle to switch it on per quote; it '
        'is mutually exclusive with "Show company name".',
    text: _TextSetting('org.quotation_custom_company_name', 'Custom company name',
        hint: 'e.g. Alfa Trading Co.'),
  ),

  _AdminToggle(
    'org.cbr_collection_columns',
    'Collection columns on Customer Balance Report',
    'Show blank "Receipt #" and "Amount Collected" columns in the Customer '
        'Balance Report print/PDF — for recording collections during a route run.',
  ),

  _AdminToggle(
    'org.pa_approval_enabled',
    'Payment Advice approval flow',
    'When ON, a new Payment Advice is saved as "Pending" and must be approved '
        'by one of the users selected below before it is final. When OFF, a '
        'saved advice is approved immediately.',
    users: _UsersField('org.pa_approvers', 'Users allowed to approve'),
  ),

  _AdminToggle(
    'org.pa_signatures',
    'Signatures on Payment Advice print',
    'When ON, the Payment Advice print shows the creator\'s and approver\'s '
        'signature images (and the company stamp with the approval) above their '
        'names. Signatures are captured at the moment each person creates or '
        'approves the advice. Upload them under "Signatures & Company Stamp" below.',
  ),

  _AdminToggle(
    'org.pa_approval_watermark',
    'Approval watermark on Payment Advice print',
    'When ON, an approved Payment Advice prints with a faint grid of '
        '"Approved by <name> · <date time>" marks (with the approver\'s '
        'signature, if uploaded) across the page — light enough not to affect '
        'reading, but on every copy so Accounts can match it to the approval.',
  ),

  _AdminToggle(
    'org.si_price_editable',
    'Editable prices on Sales Invoices',
    'When ON, the unit price on a Sales Invoice can be edited before it is saved/posted '
        '(in addition to the discount). When OFF (default), the price is fixed from the '
        'order and only the discount is adjustable.',
  ),

  _AdminToggle(
    'org.sri_price_edit',
    'Restrict price editing on Sales Return Invoices',
    'When ON, only the users selected below can edit unit prices and discounts '
        'on a draft Sales Return Invoice — everyone else sees them read-only. '
        'Admins and master admins can always edit. When OFF (default), any user '
        'can edit prices on a draft SRI.',
    users: _UsersField('org.sri_price_edit_users', 'Users allowed to edit SRI prices'),
  ),

  _AdminToggle(
    'org.po_approval_required',
    'Require approval for Purchase Orders',
    'When ON, a saved Purchase Order stays "Pending approval" until a user with '
        'the "Approve Purchase Order" permission approves it. Only approved POs '
        'appear in the GRN selection. The approval is recorded in the PO audit '
        'trail and shown on the printed PO.',
  ),
  _AdminToggle(
    'org.po_reject_notify',
    'On-screen alert when a Purchase Order is rejected',
    'When ON (and the PO approval flow is on), rejecting a PO plays a ding, '
        'shows a banner with the rejection reason and adds a pendency badge for '
        'the users selected below. The badge clears once one of them '
        'acknowledges (logged in the PO audit trail). If no users are selected, '
        'the PO\'s creator is alerted instead. Push / email for rejections are '
        'set in Notifications above.',
    users: _UsersField('org.po_reject_notify_users', 'Users to notify'),
  ),
  _AdminToggle(
    'org.po_show_stock_consumption',
    'Show stock & 3-month consumption on Purchase Order',
    'On the Purchase Order screen, show each line item\'s current on-hand stock '
        'for the PO branch and its average monthly consumption (sales/issues) over '
        'the last 3 months — to guide ordering quantities.',
  ),
  _AdminToggle(
    'org.po_fg_stock',
    'Show finished-goods stock on Purchase Order',
    'For factory branches buying raw materials: on each PO line, also show the '
        'on-hand stock of the FINISHED product(s) whose BOM uses that raw item — '
        'so you can assess finished availability before re-ordering raw. The '
        'raw-to-finished link comes from your Product Assemblies (BOMs). Choose '
        'below which branch\'s finished stock to compare (e.g. the central '
        'warehouse), or all branches combined.',
    branch: _BranchField('org.po_fg_branch_id', 'Compare finished-goods stock at'),
  ),
  // _AdminToggle('org.some_flag', 'Title shown to admin', 'What it does.'),

  _AdminToggle(
    'org.ask_labels_after_production',
    'Ask for labels after production',
    'When ON (default), after a Job Card batch or a Production Voucher is posted, the label dialog opens '
        'with one label per unit made (the count can be changed, or press Cancel to skip). '
        'Turn OFF to stop asking — labels can still be printed any time from the batch or voucher.',
    defaultOn: true,
  ),
  _AdminToggle(
    'org.job_ack_flow',
    'New job alert & acknowledgement (Job Cards)',
    'When ON, a loud buzzer sounds on open Job Card screens whenever a new job '
        'is created, and repeats every 5 minutes (for ~20 seconds) until someone '
        'acknowledges it. Opening the job shows a "Noted" pop-up; the moment any '
        'user clicks Noted, the alert stops for everyone and who acknowledged it '
        '(and when) is recorded in the job\'s audit trail. Adds a "Note & Print" '
        'button that acknowledges and prints in one step.',
  ),
  _AdminToggle(
    'org.job_ack_skip_admin',
    'Skip admins for the new-job buzzer',
    'When ON, admin and master-admin users are NOT interrupted by the new-job '
        'buzzer and banner — the pendency count still shows on their menu so they '
        'can see pending jobs, but the loud alert is left to the floor/operational '
        'users. Only applies when the new-job alert above is ON.',
  ),
  _AdminToggle(
    'org.job_card_price_restrict',
    'Restrict who can see Job Card prices',
    'When ON, Job Card prices — component costs, labour/overhead, totals, and the '
        'priced "Print / PDF" — are shown only to admins and the specific users you '
        'select below. Everyone else still sees the full Job Card and can print the '
        'internal shop-floor copy, just without any costing. When OFF (default), the '
        'existing production-cost report permission governs who sees prices.',
    users: _UsersField('org.job_card_price_users', 'Users allowed to see Job Card prices'),
  ),
  _AdminToggle(
    'org.transfer_alert_skip_admin',
    'Skip admins for the stock-transfer buzzer',
    'When ON, admin and master-admin users are NOT interrupted by the '
        'stock-transfer acceptance buzzer and banner — the pendency count still '
        'shows on their Inventory menu, but the loud alert is left to the branch '
        'users who accept transfers.',
  ),
  _AdminToggle(
    'org.processor_overdue_reminder',
    'Reminders for stock overdue at processors',
    'When ON, a daily digest of stock still sitting at processor / off-site '
        'locations past its return-due date is sent as a push to the selected '
        'users and an email to the addresses below — so nothing is forgotten at '
        'a coater/printer. Runs once a day while anything is overdue; returning '
        'the stock clears it automatically. Leave both blank to send to no one.',
    users: _UsersField('org.processor_overdue_users', 'Users to notify (push)'),
    text: _TextSetting('org.processor_overdue_emails', 'Email recipients',
        hint: 'comma-separated email addresses'),
  ),

  _AdminToggle(
    'org.customer_edit_alert',
    'Email alert when a customer is edited',
    'When an existing customer record is edited (not newly created), email the '
        'recipients below a note of who changed which fields on which customer. '
        'A lightweight event-audit notification. Leave recipients blank to send '
        'to no one.',
    text: _TextSetting('org.customer_edit_alert_emails', 'Alert recipients',
        hint: 'Comma- or newline-separated email addresses'),
  ),

  _AdminToggle(
    'org.asset_maintenance_reminder',
    'Email reminders for due asset maintenance',
    'When ON, a daily digest of assets whose next scheduled maintenance is '
        'overdue or falls within the lead time below is emailed to the '
        'recipients. Servicing an asset (which sets its next due date) clears it '
        'from the reminder automatically. Leave recipients blank to send to no one.',
    number: _NumberField(
        'org.asset_maintenance_reminder_days', 'Remind ahead by', 7,
        suffix: 'days'),
    text: _TextSetting(
        'org.asset_maintenance_reminder_emails', 'Reminder recipients',
        hint: 'Comma- or newline-separated email addresses'),
  ),

  _AdminToggle(
    'org.asset_custodian_reminder',
    'Remind custodians directly (SMS + email)',
    'When ON, each asset\'s custodian is reminded personally when its maintenance '
        'enters the lead time above, again on the due day, and weekly while overdue: '
        'by SMS to their phone (uses Settings ▸ SMS Notifications, which must be enabled) '
        'and by email if the custodian has one. Custodians without a phone or email are skipped.',
  ),

  _AdminToggle(
    'org.backup_enabled',
    'Daily data backup',
    'When ON, a zipped CSV export of all of this organization\'s data (one file '
        'per table) is sent every night to the places ticked under "Send backups to" '
        'below — email (recipients here, up to about 24 MB) and/or the company\'s '
        'Google Drive.',
    text: _TextSetting('org.backup_emails', 'Backup recipients',
        hint: 'Comma- or newline-separated email addresses'),
  ),

  _AdminToggle(
    'org.go_paperless',
    'Go Paperless — Cash Receipts',
    'When ON: the salesperson app issues the CR# itself (a number per person, '
        'e.g. CR-AH-0043) instead of asking for the paper slip number, and the Cash '
        'Receipt Voucher screen issues numbers for office entries. A manual CR ref can '
        'still be typed (optional). Collections recorded by the field and the office wait '
        'in Pending collections, from which one CRV is posted; any CRV line can be shared '
        'with the customer as a receipt. When OFF: the app and Record collection ask for the '
        'paper CR number as before (required) and no system number is issued. Typing a CRV '
        'directly works in both modes.',
  ),

  _AdminToggle(
    'org.collections_approval',
    'Require approval for collections',
    'When ON, a collection (from the field, the office or a customer page) must be '
        'approved before it can be added to a Cash Receipt Voucher. The approvers are '
        'chosen by a master admin (Receipt Vouchers → Approvals → Approvers), any one of '
        'them can approve, and nobody approves their own entry unless they are the only '
        'approver. Approvers can tick several collections and approve or reject them in one go; '
        'a rejection needs a reason. Collections recorded before you turn this on also need '
        'approval. When OFF, collections go to Pending collections as before.',
  ),

  _AdminToggle(
    'org.delivery_flow_enabled',
    'Delivery flow for Delivery Orders',
    'When ON, Delivery Orders track delivery separately from invoicing: a DO '
        'can be dispatched, assigned to a driver, and marked Delivered, and '
        'shows two tags (Delivered + Invoiced / Invoice Pending). When OFF, a '
        'DO is considered complete once invoiced — no dispatch needed — and '
        'shows only its billing status.',
  ),

  _AdminToggle(
    'org.npl_enabled',
    'New Product Launch (NPL)',
    'When ON, Sales gets a "New Product Launch" screen to track a focused '
        'launch of one product: pick the product, dates and target outlets '
        '(customer groups, routes or all customers), then watch outlets '
        'covered, quantity and value sold, and repeat orders, taken from sales '
        'invoices. Who can open it is set under Permissions. When OFF, the '
        'screen is hidden.',
  ),

  _AdminToggle(
    'org.customer_targets_enabled',
    'Customer sales targets',
    'When ON, each customer carries a monthly sales target. The target and '
        'this month\'s achievement (from sales invoices) appear on the customer '
        'profile and in CRM 360, routes show accumulated targets, and the '
        'Performance section becomes available. When OFF, targets are hidden '
        'everywhere.',
  ),

  _AdminToggle(
    'org.pri_price_editable',
    'Editable price on Purchase Return Invoices',
    'When ON, users can type any unit price on a Purchase Return Invoice. When '
        'OFF (default), the price is frozen to each product\'s Cost Price and '
        'the return value is adjusted only through Discount. Either way a zero '
        'price is never allowed — value is reduced via Discount, not a zero '
        'price. Admins and master admins can always edit the price regardless '
        'of this setting.',
  ),

  _AdminToggle(
    'org.pi_auto_purchase_discount',
    'Auto-apply product Purchase Discount on Purchase Invoices',
    'When ON, a new Purchase Invoice created from a GRN fills each line\'s '
        'discount % from the Purchase Discount in the product profile (you can '
        'still edit it before saving). When OFF, lines start at 0% discount, as '
        'before. Existing invoices are not changed.',
  ),
  _AdminToggle(
    'org.pi_updates_cost_price',
    'Update product Cost Price from Purchase Invoices',
    'When ON, saving a Purchase Invoice updates each line item\'s product Cost '
        'Price in the product profile to the invoiced unit cost — keeping costs '
        'current and Purchase Return pricing accurate. Only non-zero costs are '
        'written, and only products on the invoice are touched. When OFF, Cost '
        'Price is left unchanged.',
  ),

  _AdminToggle(
    'org.production_updates_cost_price',
    'Update product Cost Price from Production',
    'The manufacturing counterpart of the Purchase-Invoice setting above. When '
        'ON, posting a Production Voucher or Job Run updates the finished good\'s '
        'Cost Price in the product profile to that run\'s actual unit cost — '
        'keeping made-in-house items\' cost current the same way purchases keep '
        'bought items current. Only the finished good is touched, and only a '
        'non-zero cost is written. When OFF, Cost Price is left unchanged.',
  ),

  _AdminToggle(
    'org.foc_enabled',
    'Free-of-Cost (FOC) items on Sales Orders',
    'When ON, a separate "Free of Cost Items" section appears on the Sales Order '
        'screen. FOC lines ship to the customer at zero price (they add nothing to '
        'the invoice value — only item and quantity appear on the SO, DO and '
        'Invoice) but are still consumed at cost, so COGS is booked normally. The '
        'same product may appear once in the paid section and once in the FOC '
        'section. When OFF, the FOC section is hidden; any FOC lines already on '
        'existing orders are preserved.',
  ),

  _AdminToggle(
    'org.consignment_enabled',
    'Consignment (client-owned) items',
    'When ON, products can be marked "Client-owned (consignment)" in the product '
        'master. Such items are tracked in stock by quantity only, at zero book '
        'value: purchases post the vendor value to a Consignment Clearing account '
        '(not inventory), they add no cost to production or COGS, and you recover '
        'from the client via a manual journal voucher. When OFF, the consignment '
        'checkbox is hidden; products already flagged keep their behaviour.',
  ),
  _AdminToggle(
    'org.batch_tracking',
    'Batch & warranty tracking',
    'When ON, products can be set to track by Batch or Serial with a warranty '
        'period. GRNs then record a batch/lot and supplier warranty date for those '
        'items, production records which component batches were used (oldest '
        'first, or picked by hand) and gives serial products unit serials and '
        'carton labels. Everything can be looked up in Inventory → Batch Tracking. '
        'Serial units can be scanned on the Delivery Order and at POS, so each one '
        'records its customer and sale date (the customer warranty starts then). '
        'When OFF, nothing changes from how stock works today.',
    choice: _ChoiceField('org.bt_dispatch_scan', 'Scan serials at dispatch (Delivery Order & POS)', [
      ('off', 'Off — no scanning'),
      ('optional', 'Optional — ask, can skip'),
      ('mandatory', 'Mandatory — every unit must be scanned'),
    ], 'optional'),
  ),
  _AdminToggle(
    'org.show_product_images',
    'Show product images in the retailer app',
    'When ON, retailers browsing your catalogue see brand logos and product '
        'photos instead of a plain text list. Images are optional per product — '
        'anything without one falls back to the text row, so a partly-filled '
        'catalogue still looks deliberate. Leave this OFF until you have uploaded '
        'enough images to be worth it: switching it on with an empty catalogue '
        'shows a wall of placeholders and makes the app look broken.',
  ),

  _AdminToggle(
    'org.hide_main_groups_by_branch',
    'Hide product groups by branch',
    'When ON, choose per branch which product Main Groups to hide. A product in a '
        'hidden main group does not appear in the Products list while that branch '
        'is selected. Stock, ledgers and reports are unaffected. Set the '
        'branch/group selection in the panel below.',
  ),
  _AdminToggle(
    'org.voucher_dates_editable',
    'Allow editing dates on vouchers',
    'When ON, users can change the document date on Sales Orders, Delivery '
        'Orders, Purchase Orders, GRNs, and Purchase / Sales Invoices instead of '
        'it being fixed to the creation date. Admins can always edit dates.',
  ),

  _AdminToggle(
    'org.srn_date_editable',
    'Allow editing date on Sales Return Notes',
    'When ON, users can change the document date on a Sales Return Note (SRN) '
        'instead of it being fixed to the creation date. Admins can always edit dates.',
  ),
  _AdminToggle(
    'org.sri_date_editable',
    'Allow editing date on Sales Return Invoices',
    'When ON, the users selected below can change the date on a draft Sales '
        'Return Invoice (SRI). Once the invoice is issued the date is fixed. '
        'Admins can always change the date on a draft.',
    users: _UsersField('org.sri_date_edit_users', 'Users allowed to change the SRI date'),
  ),
  _AdminToggle(
    'org.show_org_name_sales',
    'Show company name on sale vouchers',
    'When ON (default), your organization name prints in the header of Sales '
        'Orders, Delivery Orders and Sales Invoices. Turn OFF to hide it — e.g. '
        'when printing on pre-printed letterhead. The branch name is unaffected.',
    defaultOn: true,
  ),
  _AdminToggle(
    'org.show_org_name_purchase',
    'Show company name on purchase vouchers',
    'When ON (default), your organization name prints in the header of Purchase '
        'Orders, GRNs and Purchase Invoices. Turn OFF to hide it — e.g. when '
        'printing on pre-printed letterhead. The branch name is unaffected.',
    defaultOn: true,
  ),

  // Support documents & admin review — isolated per invoice type, since each
  // has a different scenario. When ON, that invoice gains a Support Documents
  // panel; saving sends it for review and an admin approves to post (recording
  // signature + stamp). When OFF, that invoice type posts exactly as today.
  _AdminToggle(
    'org.doc_review_flow_si',
    'Support docs & admin review — Sales Invoices',
    'Applies only to Sales Invoices. Independent of the other invoice types.',
  ),
  _AdminToggle(
    'org.doc_review_flow_pi',
    'Support docs & admin review — Purchase Invoices',
    'Applies only to Purchase Invoices. Independent of the other invoice types.',
  ),
  _AdminToggle(
    'org.doc_review_flow_pri',
    'Support docs & admin review — Purchase Return Invoices',
    'Applies only to Purchase Return Invoices. Independent of the other invoice types.',
  ),

  _AdminToggle(
    'feature.qc_station',
    'QC Station — tap-to-print QC labels',
    'When ON, Manufacturing → QC Station becomes available: on a shop-floor tablet an '
        'operator picks a job, taps their RFID card, and taps a QC checkpoint to instantly '
        'print a 2"x1" QC label (checkpoint, spec, job, product, operator, time). Checkpoints '
        'are defined per product/BOM under QC Checkpoints. When OFF, the station shows a '
        'disabled notice and nothing about the job card / batch-post flow changes.',
  ),

  _AdminToggle(
    'org.pi_supervise_flow',
    'Supervision for Purchase Invoices',
    'When ON, admins get a "Supervise" action on each Purchase Invoice as an '
        'extra review layer, and a pendency counter on the Purchase → Purchase '
        'Invoices menu shows how many invoices are still awaiting supervision. '
        'Supervision is NON-BLOCKING — an invoice still posts exactly as before '
        'whether or not it has been supervised. Existing invoices were '
        'auto-supervised, so only invoices created from now on appear. This is '
        'separate from "Support docs & admin review" (that flow blocks posting '
        'until approved). When OFF, no counter shows.',
  ),

  _AdminToggle(
    'org.grn_supervise_flow',
    'Supervision, documents & comments on GRNs',
    'When ON, Goods Receipt Notes gain a Support Documents panel (attach images / '
        'PDFs, e.g. the supplier delivery challan) and an Internal Remarks trail, and '
        'admins get a "Supervise" action as an extra review layer. Supervision is '
        'NON-BLOCKING: a GRN still confirms and moves stock exactly as before whether '
        'or not it has been supervised — it only records that an admin checked it. '
        'GRN files are kept in a separate storage bucket from the invoice documents. '
        'When OFF, GRNs behave exactly as today.',
  ),

  _AdminToggle(
    'org.grn_print_labels',
    'Print labels from GRN',
    'When ON, a received Goods Receipt Note shows a "Print labels" button. It asks '
        'whether to label master packs (numbered carton labels, scanned in stock counts) '
        'or individual pieces, then prints through the Label Printing layouts and printer. '
        'When OFF, the button is hidden.',
  ),

  _AdminToggle(
    'org.jv_supervise_flow',
    'Supervision & documents on Journal Vouchers',
    'When ON, Journal Vouchers gain a Support Documents panel (attach images / '
        'PDFs, stored in a separate JV bucket and named after the voucher number), '
        'and admins get a "Supervise" action as an extra review layer. Supervision '
        'is NON-BLOCKING — the JV still posts to the general ledger exactly as before '
        'whether or not it has been supervised. When OFF, Journal Vouchers behave '
        'exactly as today.',
  ),

  _AdminToggle(
    'org.dupref_supervise_flow',
    'Supervision for duplicate references',
    'Every time a Receipt or Payment Voucher warns that a receipt, slip or '
        'transaction number is already used, it is listed in Financials → Duplicate '
        'References with what matched and what the user chose. When ON, only admins '
        'and the users picked below can supervise them, and a counter shows the ones '
        'still to review. When OFF, the list is still kept and anyone who can open '
        'the page can supervise; there is no counter.',
    users: _UsersField('org.dupref_supervisor_users', 'Also allowed to supervise duplicate references'),
  ),

  _AdminToggle(
    'org.jv_void_flow',
    'Void Journal Vouchers instead of deleting',
    'When ON, a POSTED Journal Voucher can no longer be deleted — it is "Voided" '
        'with a reason: the JV stays on record marked VOIDED, and a reversing entry '
        '(JV-…-VOID) is posted on the same date so every ledger it touched nets back '
        'to zero. Draft JVs can still be deleted (they never reached the books). '
        'When OFF, JVs keep today\'s delete button.',
  ),

  _AdminToggle(
    'org.jv_approve_flow',
    'Approval required to post Journal Vouchers',
    'When ON, a non-admin cannot post a JV to the general ledger — they "Submit for '
        'approval" and an admin then "Approve & Post". This is BLOCKING: the JV stays '
        'out of the ledger until an admin posts it. Admins can post directly. This is '
        'independent of Supervision — you can run either or both. When OFF, JVs post '
        'exactly as today.',
  ),

  _AdminToggle(
    'org.si_supervise_flow',
    'Supervision for Sales Invoices',
    'When ON, admins get a "Supervise" action on each Sales Invoice as an extra '
        'review layer, and a pendency counter on the Sales → Sales Invoice menu '
        'shows how many invoices are still awaiting supervision. Supervision is '
        'NON-BLOCKING — an invoice still posts exactly as before whether or not it '
        'has been supervised; this only records that an admin checked it. Existing '
        'invoices were auto-supervised, so only invoices created from now on '
        'appear. This is separate from "Support docs & admin review" above (that '
        'flow blocks posting until approved). When OFF, no counter shows. '
        'Admins and master admins can always supervise; use the user picker '
        'below to also allow specific non-admin users.',
    users: _UsersField('org.si_supervisor_users', 'Extra users allowed to supervise Sales Invoices'),
  ),
  _AdminToggle(
    'org.bom_supervise_flow',
    'Supervision for Bills of Material (BOMs)',
    'When ON, every new BOM needs a supervisor\'s check: a "Supervise" action '
        'appears on the BOM, a Pending filter and multi-select "Supervise selected" '
        'on the BOM list, and a pendency counter on Manufacturing → Product Assembly '
        '(BOM) — shown only to the people who can supervise. A supervisor can also '
        'Reject a BOM with a reason: it goes back to its creator (who then sees the '
        'counter) to fix and "Save & resend". Supervision is '
        'NON-BLOCKING — the BOM can be used in production straight away; this only '
        'records that it was checked. Existing BOMs were auto-supervised, so only '
        'BOMs created from now on appear. Only the users picked below can supervise '
        '(admins are not included automatically — add them here if they should).',
    users: _UsersField('org.bom_supervisor_users', 'BOM supervisors'),
  ),
  _AdminToggle(
    'org.claim_supervise_flow',
    'Supervision for Claim Processing Vouchers',
    'When ON, every finalized Claim Processing Voucher needs a supervisor\'s check: '
        'a "Supervise" action appears on the voucher, a Pending filter on the claims '
        'list, and a pendency counter on Manufacturing → Claim Processing Voucher — '
        'shown only to the people who can supervise. Supervision is NON-BLOCKING — it '
        'only records that the claim was checked. Existing claims were auto-supervised, '
        'so only claims finalized from now on appear. Admins and master admins can '
        'always supervise; use the user picker below to also allow specific users.',
    users: _UsersField('org.claim_supervisor_users', 'Extra users allowed to supervise Claim Processing Vouchers'),
  ),
  _AdminToggle(
    'org.damage_approve_flow',
    'Approval required to post Damage Stock Vouchers',
    'When ON, only approvers can post a damage write-off. Everyone else "Submits for approval" and an '
        'approver then "Approve & Post" (or sends it back with a reason). This is BLOCKING: the stock and the '
        'ledger do not change until it is approved. Admins and master admins can always approve; use the picker '
        'below to allow more people. Cannot be on together with Supervision for the same screen.',
    users: _UsersField('org.damage_approvers', 'Extra users allowed to approve Damage Stock Vouchers'),
  ),
  _AdminToggle(
    'org.damage_supervise_flow',
    'Supervision for Damage Stock Vouchers',
    'When ON, every posted Damage Stock Voucher needs a supervisor\'s check: a "Supervise" action on the voucher, a '
        'Pending filter on the list, and a pendency counter on Manufacturing → Damage Stock Voucher. Supervision is '
        'NON-BLOCKING — it only records that the write-off was checked. Existing vouchers were auto-supervised. '
        'Admins and master admins can always supervise; use the picker below to allow more people.',
    users: _UsersField('org.damage_supervisors', 'Extra users allowed to supervise Damage Stock Vouchers'),
  ),
  _AdminToggle(
    'org.closing_report_enabled',
    'Closing report (from the attendance button)',
    'When ON, the people picked below get a "Submit closing report" button in the attendance '
        'popover after they check in: tasks done, pending items and tomorrow\'s plan. They can edit it '
        'until the date changes. Reviewers see it under HR → Closing Reports. Only web users who '
        'check in from the web (Web check-in) see the button.',
    users: _UsersField('org.closing_report_users', 'Who submits a closing report', roles: ['erpUser'], emptyText: 'Nobody picked yet'),
    choice: _ChoiceField('org.closing_report_mode', 'How strict', [
      ('optional', 'Optional — missing reports are only flagged'),
      ('required', 'Required — Check out waits for the report'),
    ], 'optional'),
  ),
  _AdminToggle(
    'org.closing_report_review_extra',
    'Extra closing-report reviewers',
    'Admins can always review closing reports. Turn this ON to also pick other people who may '
        'read them (they also need the "Closing Reports" screen permission under HR).',
    users: _UsersField('org.closing_report_reviewers', 'Can review closing reports', emptyText: 'Only admins review'),
  ),
  _AdminToggle(
    'org.do_allow_no_stock',
    'Allow Delivery Orders without stock',
    'When ON, a Delivery Order can be saved even if the branch does not have enough stock '
        '(stock goes negative). Choose below which main groups this applies to — all of them, '
        'or only the ones you tick; everything else stays blocked. Sales Orders are never '
        'stock-checked. A reminder shows on the admin home screen while this is ON, so it is not '
        'left on by mistake. If the Serious Zone "Block negative stock" switch is ON, the database '
        'will still refuse negative stock.',
  ),
  _AdminToggle(
    'org.do_void_users_enabled',
    'Let chosen users void Delivery Orders',
    'Admins and master admins can always void a Delivery Order. Turn this ON to also let the '
        'users you pick below void them. A DO that already has a live Sales Invoice still has to '
        'have that invoice voided first. When OFF, only admins can void.',
    users: _UsersField('org.do_void_users', 'Users allowed to void Delivery Orders'),
  ),
  _AdminToggle(
    'org.do_supervise_flow',
    'Supervision for Delivery Orders',
    'When ON, a "Supervise" action appears on each Delivery Order as an extra '
        'review layer, and a pendency counter on the Sales → Delivery Orders '
        'menu shows how many DOs are still awaiting supervision (with a Pending '
        'filter on the screen). Supervision is NON-BLOCKING — the DO still '
        'approves, delivers and invoices exactly as before. Existing DOs were '
        'auto-supervised, so only DOs created from now on appear. Admins and '
        'master admins can always supervise; use the user picker below to also '
        'allow specific non-admin users. When OFF, no counter shows.',
    users: _UsersField('org.do_supervisor_users', 'Extra users allowed to supervise Delivery Orders'),
  ),
  _AdminToggle(
    'org.so_show_prices',
    'Sales Order: show prices (sale price from the product profile)',
    'When ON, the Sales Order screen and its print show a Rate column (the product\'s sale price from its profile) '
        'and an Amount column with the order value. The prices are for display only; the invoice still prices from the product profile when it is created. '
        'When OFF, a Sales Order shows quantities only.',
  ),
  _AdminToggle(
    'org.so_save_prompt',
    'Sales Order: show a message before an order is saved',
    'When ON, confirming a Sales Order first shows your message with two buttons. The first button saves the order; the second returns to it. '
        'Use it for a heads-up such as checking the rates, the customer or the delivery address. Leave the texts empty to use the defaults.',
    text: _TextSetting('org.so_save_prompt_text', 'Message shown', hint: 'e.g. Please check the customer, rates and delivery address before saving.'),
    moreTexts: [
      _TextSetting('org.so_save_prompt_yes', 'First button (saves the order)', hint: 'Proceed'),
      _TextSetting('org.so_save_prompt_no', 'Second button (goes back to the order)', hint: 'Go back'),
    ],
  ),
  _AdminToggle(
    'org.si_aging_footer',
    'Sales Invoice print: customer aging and balance in the footer',
    'When ON, a printed Sales Invoice ends with the customer\'s aging grid (current, 1-30, 31-60, 61-90 and '
        'over 90 days) and their current balance, as of the time of printing. When OFF, invoices print as before.',
  ),
  _AdminToggle(
    'org.si_print_choice',
    'Sales Invoice print: ask Standard or Internal',
    'When ON, printing or sharing a saved Sales Invoice first asks which version you want. '
        'Standard invoice: product prices from the price list with no discount applied. '
        'Internal invoice: the discounted prices as saved. This only changes the printout; '
        'the invoice itself is saved with its discounts exactly as before.',
  ),
  _AdminToggle(
    'org.sri_reason_required',
    'Reason mandatory on Sales Return Invoices',
    'When ON, a Sales Return Invoice cannot be issued until a reason is written '
        'in its Remarks box. The reason prints on the invoice and shows in the '
        'customer ledger. When OFF, the reason stays optional.',
  ),
  _AdminToggle(
    'org.sri_supervise_flow',
    'Supervision for Sales Return Invoices',
    'When ON, admins get a "Supervise" action on each Sales Return Invoice as an '
        'extra review layer, and a pendency counter on the Sales → Sales Return '
        'Invoice menu shows how many are still awaiting supervision. Supervision is '
        'NON-BLOCKING — the return invoice still issues/posts exactly as before '
        'whether or not it has been supervised. Existing invoices were '
        'auto-supervised, so only invoices created from now on appear. When OFF, no '
        'counter shows.',
  ),

  _AdminToggle(
    'org.customer_supervise_flow',
    'Supervision for new customers',
    'When ON, every newly-created customer must be "Supervised" by an admin or '
        'master admin. A pendency counter on the Sales → Customers menu shows how '
        'many customers are still awaiting supervision, and clears as each is '
        'supervised. Existing customers were auto-supervised, so only customers '
        'created from now on appear. Supervision is non-blocking — the customer '
        'can still be used for orders while pending. When OFF, no counter shows.',
  ),

  _AdminToggle(
    'org.purchase_return_allow_short_stock',
    'Purchase returns can exceed available stock',
    'When ON, a Purchase Return (Goods Return Note) can be saved even if the branch '
        'has less stock than the quantity returned — the user is warned and the stock '
        'goes below zero until it is corrected. When OFF, a return larger than the '
        'available stock is blocked, as today.',
  ),

  _AdminToggle(
    'org.receipt_books_flow',
    'Receipt books (issued CR serials)',
    'When ON, each salesperson is issued the serial range of their physical receipt '
        'book (Reports → Receipt Books). In the app, a collection\'s CR# must be an '
        'unused slip from their own open book — the next slip is filled in, a wrong or '
        'already used number is refused, and a torn slip is marked "Cancelled" with a '
        'reason. Receipt Books shows every book with used / cancelled / unused slips and '
        'flags skipped, repeated and out-of-order slips. Admins can always issue books; '
        'add more users below (this works whether the switch is ON or OFF, so books can '
        'be issued before the app starts checking). When OFF, the CR# works as today.',
    users: _UsersField('org.receipt_book_issuer_users', 'Also allowed to issue receipt books',
        emptyText: 'No users selected — only admins can issue'),
    companionWhenOff: true,
  ),

  _AdminToggle(
    'org.customer_deactivate_access',
    'Customer deactivation access',
    'Admins can always deactivate and activate customers. When ON, the users '
        'picked below can do it too — on the web Customers page and in the app. '
        'When OFF, only admins can.',
    users: _UsersField('org.customer_deactivate_users', 'Also allowed to deactivate / activate customers'),
  ),

  _AdminToggle(
    'org.quick_costing_cost_access',
    'Quick Costing: show costs and profit to everyone',
    'Admins always see material costs, labour, overheads, profit and margin on '
        'Manufacturing → Quick Costing. When ON, everyone who can open Quick Costing sees '
        'them too and can change the profit and the price. When OFF, other users '
        'see only the selling price, worked out with the default profit set on '
        'the Quick Costing page.',
  ),

  _AdminToggle(
    'org.intel_delete_access',
    'Users can delete Intelligence items',
    'Master admins can always remove a shop\'s Placement Audit survey or Competitor '
        'Spottings (the bin next to the shop on those screens). When ON, the users '
        'picked below can do it too. When OFF, only master admins can. The phones '
        'drop removed surveys on their next refresh.',
    users: _UsersField('org.intel_delete_users', 'Also allowed to delete Intelligence items'),
  ),

  _AdminToggle(
    'org.audit_location_tracking',
    'Auditor location tracking',
    'When ON, the auditor\'s location is checked against the shop for every '
        'feedback, and shown in the app, on the audit trail and in the reports '
        '(At shop / away). When OFF, no location is taken or shown anywhere for '
        'auditors, and the location columns are left out of the reports.',
    defaultOn: true,
  ),

  _AdminToggle(
    'org.menu_rail',
    'Alternative menu template',
    'The organization\'s default menu style. OFF: the classic menus. ON: the template picked below replaces the '
        'vertical (sidebar) menu, and the top-bar / sidebar switch button still works. Each person can also choose '
        'their own style from their user menu (top right → Menu style); that choice follows them to any computer and '
        'beats this default. Permissions and counters are the same in every style.',
    choice: _ChoiceField('org.menu_template', 'Template', [
      ('rail', 'Icon rail: slim icons, screens open in a side panel'),
      ('launchpad', 'Launchpad: an Apps button opens a grid of modules'),
      ('pinned', 'Pinned panel: icon rail with an always-open screen list'),
      ('drawer', 'Slide-over drawer: a menu button opens over the page'),
      ('dock', 'Bottom dock: module icons along the bottom'),
      ('tabs', 'Screen tabs: icon rail plus tabs for open screens'),
    ], 'rail'),
  ),

  _AdminToggle(
    'org.time_24h',
    '24-hour time',
    'How times are shown on every screen and print for this organization. OFF: 12-hour (2:30 PM). '
        'ON: 24-hour (14:30). Others see the change the next time they open or reload Opstation.',
  ),

  _AdminToggle(
    'org.web_update_prompt',
    'New version pop-up on the web',
    'When a new version of Opstation is published, web users see "A new version of Opstation is out" with a '
        'Refresh button. Turn OFF if the pop-up disturbs routine work: nobody sees it, and everyone gets the new '
        'version the next time they open or reload Opstation. For this organization only.',
    defaultOn: true,
  ),

  _AdminToggle(
    'org.app_update_banner',
    'Ask old apps to update',
    'Phones on an app build older than the minimum below show a "Please update Opstation" banner with a Play Store '
        'button on their home screen. It only warns: nobody is blocked from working. Operations → App Versions lists '
        'who is on which version. This setting is for this organization only.',
    number: _NumberField('org.app_min_build', 'Minimum app build number', 0),
  ),

  _AdminToggle(
    'org.reimb_rate_print',
    'Rate per km on Trip Summaries',
    'The rate below is applied on every Trip Summary and Combined Trip Summary (web and app): the Reimbursement '
        'section prints the rate, the distance amount, a line for other allowances, the total and Approved by. '
        'The Combined Trip Summary screen shows the amount too. The same rate is used by Reimbursement approvals. '
        'Turn OFF to leave rate and amounts blank on the print.',
    number: _NumberField('org.reimb_rate_km', 'Rate per km (Rs, 0 = blank)', 0, decimal: true),
    defaultOn: true,
    companionWhenOff: true,
  ),

  _AdminToggle(
    'org.reimb_allowance_print',
    'Allowance per day on Trip Summaries',
    'Set an allowance per day and every Trip Summary / Combined Trip Summary (web and app) adds it for each day '
        'on the sheet (days already paid are left out), then prints the Total Amount (distance amount + allowances). '
        'Leave it at 0 and the Other Allowances and Total lines stay blank to fill in by hand. '
        'Works whether or not Reimbursement approvals is on.',
    number: _NumberField('org.reimb_allowance_day', 'Allowance per day (Rs, 0 = blank)', 0, decimal: true),
    defaultOn: true,
    companionWhenOff: true,
  ),

  _AdminToggle(
    'org.reimb_approvals',
    'Reimbursement approvals',
    'Every Trip Summary / Combined Trip Summary a driver or salesperson generates goes to '
        'Operations → Reimbursement Approvals. The approvers below approve or reject it; accounts mark it paid. '
        'If the same trips are generated again later, the PDF says they are already fully or partly paid. '
        'After approval: either accounts mark it paid on that screen, or an approved Payment Advice is made '
        'automatically (one per claim; needs the rate per km) and the claim turns Paid when that advice is marked paid. '
        'Push alerts: Admin Settings → Notifications → Reimbursements.',
    users: _UsersField('org.reimb_approvers', 'Approvers', emptyText: 'Nobody picked — admins approve'),
    choice: _ChoiceField('org.reimb_after_approval', 'After approval', [
      ('mark_paid', 'Accounts mark it paid here'),
      ('payment_advice', 'Create a Payment Advice'),
    ], 'mark_paid'),
  ),

  _AdminToggle(
    'org.reimb_payers_only',
    'Only these users can mark reimbursements paid',
    'For "Accounts mark it paid here". When ON, only the users picked below (e.g. accounts) see the Mark paid button. '
        'When OFF, anyone who can open Reimbursement Approvals can mark an approved claim paid. '
        'Not used when a Payment Advice is created — the advice is paid as usual.',
    users: _UsersField('org.reimb_payers', 'Who can mark paid', emptyText: 'Nobody can mark paid yet'),
  ),

  _AdminToggle(
    'org.count_live',
    'Stock counts are LIVE',
    'OFF (practice mode): counting, recounts and approvals all work, but Post never changes stock. '
        'Use it to train staff and test. ON: Post creates a real stock adjustment. '
        'A count keeps the mode it was started in. Clear practice counts on the Stock Counts screen before going live.',
  ),

  _AdminToggle(
    'org.count_approvers_on',
    'Stock counts: who can approve',
    'Stock > Stock counts. Admins can always review and post a count. Pick other people here to let them accept or '
        'reject differences and post the count too. Nobody can approve an item they counted themselves.',
    users: _UsersField('org.count_approvers', 'Approvers', emptyText: 'Nobody picked — admins only'),
    defaultOn: true,
    companionWhenOff: true,
  ),

  _AdminToggle(
    'org.count_supervisors_on',
    'Stock counts: supervisors (third count)',
    'When a recount disagrees with both the book and the first count, a supervisor counts it a third time. '
        'Pick Storekeepers who may do that. Without one, a disagreement waits.',
    users: _UsersField('org.count_supervisors', 'Supervisors', roles: ['storekeeper'], emptyText: 'Nobody picked — third counts wait'),
    defaultOn: true,
    companionWhenOff: true,
  ),

  _AdminToggle(
    'org.count_recount_required',
    'Stock counts: recount every difference',
    'ON (recommended): any item that does not match the book is recounted blind by a different Storekeeper before an '
        'approver can accept it. OFF: differences go straight to the approver.',
    defaultOn: true,
  ),

  _AdminToggle(
    'org.count_reason_required',
    'Stock counts: reason required to accept',
    'ON (recommended): accepting a difference needs a reason (Damaged, Missing, Found extra, Wrong entry earlier, '
        'Pack size mix-up, Other with a note).',
    defaultOn: true,
  ),

  _AdminToggle(
    'org.count_score_on',
    'Stock counts: accuracy score',
    'Shows each counter a score on the Storekeeper app, and approvers a score per counter. Each item they counted first is '
        'compared with the final figure (the recount, or the book when nothing was recounted): same number = exact, within '
        'the limits below = close, anything else = off. Score = (exact + close x credit) / items counted, over the last few '
        'posted counts. Also editable from the gear on Stock > Stock counts.',
    number: _NumberField('org.count_score_close_qty', 'Close if off by up to', 2, suffix: 'pieces'),
    choice: _ChoiceField('org.count_score_close_pct', '...or up to this share of the item', [
      ('0', '0%'), ('1', '1%'), ('2', '2%'), ('5', '5%'), ('10', '10%'),
    ], '2'),
    moreChoices: [
      _ChoiceField('org.count_score_close_credit', 'Credit for a close item', [
        ('0', '0%'), ('25', '25%'), ('50', '50%'), ('75', '75%'), ('100', '100%'),
      ], '50'),
      _ChoiceField('org.count_score_last', 'Average of the last', [
        ('5', '5 counts'), ('10', '10 counts'), ('20', '20 counts'), ('50', '50 counts'),
      ], '10'),
    ],
    defaultOn: true,
    companionWhenOff: true,
  ),

  _AdminToggle(
    'org.count_schedule_on',
    'Stock counts: daily quick count',
    'Items per branch in the daily quick count, how many random extras it adds, and how often each class is counted. '
        'A = top 80% of the last 90 days\' outgoing value, B = the next 15%, C = the rest. Updated every night.',
    number: _NumberField('org.count_quick_size', 'Items in a quick count', 15, suffix: 'items'),
    choice: _ChoiceField('org.count_days_a', 'Class A counted every', [
      ('7', '7 days'), ('14', '14 days'), ('21', '21 days'), ('30', '30 days'),
    ], '14'),
    moreChoices: [
      _ChoiceField('org.count_days_b', 'Class B counted every', [
        ('28', '28 days'), ('42', '42 days'), ('60', '60 days'), ('90', '90 days'),
      ], '42'),
      _ChoiceField('org.count_days_c', 'Class C counted every', [
        ('90', '90 days'), ('120', '120 days'), ('180', '180 days'), ('365', '1 year'),
      ], '120'),
      _ChoiceField('org.count_random_extra', 'Random extra items', [
        ('0', 'None'), ('1', '1'), ('2', '2'), ('3', '3'), ('5', '5'),
      ], '2'),
    ],
    defaultOn: true,
    companionWhenOff: true,
  ),

  _AdminToggle(
    'org.compliance_reminders',
    'Licences & Compliance reminders',
    'When a licence, certificate or filing comes due (its "remind before" days) or expires, the item\'s '
        'responsible person and the users picked below get a push notification and a bell alert. '
        'Once when due, once on expiry, then weekly while expired. Paused while a renewal is applied.',
    users: _UsersField('org.compliance_alert_users', 'Also alert these users', emptyText: 'Only each item\'s responsible person is alerted'),
  ),

  _AdminToggle(
    'org.fleet_alerts',
    'Fleet service alerts',
    'When a vehicle\'s service comes due (within the km below, or 7 days) or becomes overdue, '
        'its assigned driver(s) and the users picked below get a push notification and a bell alert. '
        'Once when due, once when overdue, then weekly while overdue. Km are added every night from the '
        'drivers\' trips and deliveries.',
    number: _NumberField('org.fleet_alert_km', 'Alert ahead by', 200, suffix: 'km'),
    users: _UsersField('org.fleet_alert_users', 'Also alert these users', emptyText: 'Only the vehicle\'s drivers are alerted'),
  ),

  _AdminToggle(
    'org.dua_safar',
    'Play dua-e-safar when a driver starts a route',
    'On: the driver app plays the dua for travelling (with its translation, about 15 seconds) when a delivery job or a '
        'free route starts, in place of the start chime. Off (default): the normal chime.',
  ),

  _AdminToggle(
    'org.pod_photo_optional',
    'Proof-of-delivery photo is optional',
    'Off (default): the driver must take a photo before marking a stop delivered or picked up. '
        'On: the photo is optional and the driver can confirm without one. '
        'A photo is always required when a stop is marked failed.',
  ),

  _AdminToggle(
    'org.fleet_scan_start',
    'Drivers scan the vehicle QR to start a route',
    'On: the driver app has no "Slide to start" for delivery jobs and free routes. The driver scans the QR '
        'pasted on the vehicle, which starts the route and assigns that vehicle to him (he is taken off any other '
        'vehicle). A vehicle whose other driver is out on a job cannot be scanned. Print the QR labels from Logistics → Fleet. '
        'Assigning drivers by hand on the web works either way. Off: works as before.',
  ),

  _AdminToggle(
    'org.float_alerts',
    'Floating alerts',
    'A new notification also appears as a small card in a corner of the screen, with a short chime, '
        'and goes away by itself. Same alerts as the bell (what you set in Notifications above); the bell keeps all of them. '
        'Shown only while Opstation is open and visible. Opening one from the card marks it read; '
        'one that goes away by itself stays unread in the bell. Each person can turn the chime off for their own device with the speaker '
        'button in the bell.',
    number: _NumberField('org.float_alerts_seconds', 'Stays for', 6, suffix: 'seconds (3 to 30)'),
    choice: _ChoiceField('org.float_alerts_position', 'Position', [
      ('top_right', 'Top right'),
      ('bottom_right', 'Bottom right'),
    ], 'top_right'),
    moreChoices: [
      _ChoiceField('org.float_alerts_sound', 'Sound', [
        ('chime', 'Short chime'),
        ('off', 'No sound'),
      ], 'chime'),
      _ChoiceField('org.float_alerts_max', 'Shown at once', [
        ('1', '1'),
        ('2', '2'),
        ('3', '3'),
        ('4', '4'),
        ('5', '5'),
      ], '3'),
      _ChoiceField('org.float_alerts_hover', 'Mouse over an alert', [
        ('pause', 'Pause the countdown'),
        ('none', 'Keep counting'),
      ], 'pause'),
    ],
    defaultOn: true,
  ),

  _AdminToggle(
    'org.web_checkin',
    'Web check-in on office Wi-Fi',
    'ERP users can check in and out from Opstation while connected to an office network. '
        'The clock icon next to the bell throbs to remind them to check in, and again '
        '15 minutes before their shift ends to check out. Their login email must match the '
        'email on their employee record. Add the office networks below.',
  ),

  _AdminToggle(
    'org.route_guide',
    'Smart route guide',
    'Shows salespeople a short brief for each shop on their route behind an "i" on the '
        'shop card. The "i" pulses on the nearest shop and on the shop card that is open; '
        'tapping it shows everything ticked below. Shop notes are added in Customer 360. '
        'Salespeople don\'t have to fill in anything.',
    choice: _ChoiceField('org.route_guide_lang', 'Language', [
      ('en', 'English'),
      ('ur', 'Urdu (اردو)'),
      ('both', 'English + Urdu'),
    ], 'en'),
  ),

  _AdminToggle(
    'org.intel_autopilot',
    'Auto Pilot — placement scores update from sales',
    'When ON, a shop\'s placement score is also updated by what it buys. If a shop '
        'has 6 of 10 placements and buys one of the missing 4, that item counts as '
        'placed and the score goes to 7/10 — no survey needed. A shop with no survey '
        'gets a score from its invoices (2 of 10 bought = 20%). A return that cancels '
        'the only sale takes the item off again; a survey-found item stays. Only items '
        'linked to system products (Intelligence → Products) are picked up. Turning it '
        'OFF goes back to surveys only (you can choose to keep the current results).',
    choice: _ChoiceField('org.intel_autopilot_mode', 'Score comes from', [
      ('survey_invoice', 'Surveys + Sales invoices'),
      ('survey', 'Surveys only'),
    ], 'survey_invoice'),
    moreChoices: [
      _ChoiceField('org.intel_autopilot_days', 'An invoiced item counts as placed for', [
        ('30', '30 days'),
        ('60', '60 days'),
        ('90', '90 days'),
        ('180', '180 days'),
      ], '90'),
      _ChoiceField('org.intel_autopilot_conflict', 'When a survey and an invoice disagree', [
        ('latest', 'Latest one wins'),
        ('survey', 'Survey always wins'),
      ], 'latest'),
    ],
  ),

  _AdminToggle(
    'org.auditor_group_scope',
    'Limit auditors to customer groups',
    'When ON, each auditor sees and gives feedback on only the shops in the customer groups '
        'ticked for them below (e.g. Paklite, Popular) — surveyed or not. An auditor '
        'with no group ticked still sees all shops.',
  ),

  _AdminToggle(
    'org.customer_edit_supervise_flow',
    'Supervision for customer edits',
    'When ON, every change to an existing customer — from the web, the app or an '
        'import — is recorded with what changed (old → new) and waits for a '
        'supervisor. The change applies straight away; the supervisor opens '
        'Customer 360 (a red dot shows which customers have changes) and taps '
        'Supervise, or Revert to put the old values back. Admins and master admins '
        'can always supervise; add more users below. The email alert on edits '
        'works as before.',
    users: _UsersField('org.customer_edit_supervisor_users', 'Also allowed to supervise customer edits'),
  ),
  _AdminToggle(
    'org.field_location_capture',
    'Salesperson can add shop location',
    'When ON, a salesperson on a route can add a shop\'s location from the stop: '
        'the camera opens, GPS sharpens while they take a photo of the shop, and '
        'the photo is stamped with the coordinates (it waits until the GPS is '
        'within the accuracy limit set in the app). The location is saved to the '
        'customer and always goes for review in Customer 360 → Overview → Location, '
        'with the photo.',
    choice: _ChoiceField('org.field_location_capture_scope', 'Which shops', [
      ('missing', 'Only shops with no saved location'),
      ('any', 'Any shop (also corrects a saved location)'),
    ], 'missing'),
  ),

  _AdminToggle(
    'org.surveyor_location_supervise',
    'Supervision for surveyor locations',
    'Surveyors add and correct shop locations with a photo. When ON, each '
        'location they save waits for a supervisor in Customer 360 → Overview → '
        'Location, like the salespeople\'s. When OFF, it is applied straight away '
        '(the photo is still kept in the shop\'s location history).',
  ),

  _AdminToggle(
    'org.loc_fix_warning',
    'Wrong-location warnings in the app',
    'When ON, a stop whose saved location is shared with a different shop shows '
        '"Saved location looks wrong — capture it at the shop", and the app warns '
        'before anyone saves a location another shop already uses. Choose the '
        'language the salespeople see. When OFF, neither warning shows.',
    defaultOn: true,
    choice: _ChoiceField('org.loc_fix_warning_lang', 'Language', [
      ('en', 'English'),
      ('ur', 'Urdu (اردو)'),
      ('both', 'English + Urdu'),
    ], 'en'),
  ),

  // ── Field ordering (salesperson app order screen) ──
  _AdminToggle(
    'org.field_show_stock',
    'Show stock on the order screen',
    'When ON, salespeople see how much of each product is in stock while they take '
        'an order in the app. Choose whether they see In stock / Few left / Out of '
        'stock, or the exact quantity. When OFF, no stock shows.',
    choice: _ChoiceField('org.field_stock_style', 'Show stock as', [
      ('level', 'In stock, Few left, Out of stock'),
      ('qty', 'The exact quantity in stock'),
    ], 'level'),
  ),
  _AdminToggle(
    'org.field_block_out_of_stock',
    'Stop orders for out-of-stock items',
    'When ON, the app does not let a salesperson order a product that is out of '
        'stock. When OFF, they can take the order anyway and the office decides '
        'whether to ship, wait or replace it.',
  ),
  _AdminToggle(
    'org.field_spec_grids',
    'Spec grids on the order screen',
    'When ON, products in the same family show as one card in the app, one spec by '
        'another (for example watt by colour), so the salesperson fills a whole '
        'family at once. Products without a family show as single lines. Set the '
        'families in Products → Spec grids.',
  ),
  _AdminToggle(
    'org.field_order_in_packs',
    'Order in packs (Ctn, Bundle, Box)',
    'When ON, salespeople order in each product\'s pack, such as Ctn of 24 or Bundle '
        'of 10, and can add loose pieces too. Uses the pack name and pieces per '
        'carton set on the product. Products without a pack size are ordered in pieces.',
  ),
  _AdminToggle(
    'org.field_free_pick',
    'Salesperson picks free pieces',
    'When ON, and an offer lets the shop choose its free pieces (same size, any colour '
        'or type), the salesperson picks them in the app. They go on the field order as '
        'free lines and are added to the Sales Order when the order is approved.',
  ),
  _AdminToggle(
    'org.field_repeat_last',
    'Show the shop\'s last order with Repeat',
    'When ON, the order screen shows what the shop bought last time, with one tap to '
        'copy a line or the whole order. Choose how far back to look.',
    choice: _ChoiceField('org.field_repeat_days', 'Look back', [
      ('30', '30 days'),
      ('90', '90 days'),
      ('180', '180 days'),
    ], '90'),
  ),

  _AdminToggle(
    'org.product_supervise_flow',
    'Supervision for new products',
    'When ON, every newly-created product must be "Supervised" by an admin or '
        'master admin. A pendency counter on the Inventory → Products menu shows '
        'how many products are still awaiting supervision, and clears as each is '
        'supervised. Existing products were auto-supervised, so only products '
        'created from now on appear. Supervision is non-blocking — the product '
        'can still be used while pending. When OFF, no counter shows.',
  ),

  _AdminToggle(
    'org.asset_supervise_flow',
    'Supervision for assets (add & edit)',
    'When ON, every new asset AND every change to an existing asset (details, '
        'branch, custodian, status — including Reassign / move and CSV import) '
        'goes to the supervisors picked below for a check. The asset shows '
        '"Awaiting supervision" with exactly what changed (old → new) since the '
        'last check; a supervisor presses Supervise, or Reject with a reason — it '
        'then goes back to the person who changed it to fix and resend. A '
        'pendency counter shows on Management → Assets, and alerts can be set in '
        'Admin Settings → Notifications (Assets). Supervision is NON-BLOCKING — '
        'the asset works as normal while it waits. Existing assets were '
        'auto-supervised. Only the users picked below can supervise (admins are '
        'not included automatically — add them here if they should).',
    users: _UsersField('org.asset_supervisor_users', 'Asset supervisors'),
  ),

  _AdminToggle(
    'org.asset_suggest_flow',
    'Suggest assets from accounts',
    'When ON, every NEW entry that adds value to one of the accounts picked below '
        '(e.g. Plant & Machinery — any account works) shows up on Management → Assets '
        'as a highlighted suggestion: the amount, the document, the supplier and the '
        'narration. Press "Create asset" (the form comes pre-filled; one suggestion can '
        'become several assets) or "Dismiss" with a reason. Only entries made after an '
        'account is picked count — nothing from the past. Voiding the document removes '
        'its suggestion. A counter shows on Management → Assets, and alerts can be set in '
        'Admin Settings → Notifications (Assets → Asset suggestion).',
    users: _UsersField('org.asset_suggest_accounts', 'Accounts to watch', accounts: true),
  ),

  _AdminToggle(
    'org.schemes_enabled',
    'Schemes & Offers engine',
    'When ON, the Schemes & Offers tool goes live: as a salesperson builds a '
        'Sales Order or Sales Invoice, the app detects any eligible scheme '
        '(Buy X get Y free, or a quantity-slab discount) for that customer, '
        'branch and the products on the voucher, and suggests it — the user '
        'confirms before it is applied. FOC free goods are added on the Sales '
        'Order; slab discounts are applied on the Sales Invoice. Create and '
        'manage the schemes under Sales → Schemes & Offers (each scheme also '
        'has its own active switch and validity dates). When OFF, nothing is '
        'suggested and no scheme is applied, but you can still build schemes. '
        'This same switch is mirrored at the top of the Schemes screen.',
  ),

  _AdminToggle(
    'org.station_master_enabled',
    'Station Master assistant',
    'When ON, a "Station Master" helper bubble appears for everyone in this '
        'org. Users can ask plain-language questions about their own data — '
        'stock of a product, a customer\'s balance, today\'s sales or '
        'collection, what\'s pending approval, or where a voucher is. It only '
        'answers from the areas each user is already allowed to see, and only '
        'about system data — nothing general. When OFF, the bubble is hidden.',
  ),
];

/// A module-wise grouping of the flat [_toggles] list, so Admin Settings reads
/// as organised sections instead of one long wall of switches. Each toggle key
/// appears in exactly one group; any key not listed here falls into "Other".
class _ToggleGroup {
  final String title;
  final IconData icon;
  final List<String> keys;
  const _ToggleGroup(this.title, this.icon, this.keys);
}

const List<_ToggleGroup> _toggleGroupsOrder = [
  _ToggleGroup('Sales & Customers', Icons.storefront_outlined, [
    'org.modern_look',
    'org.retailer_info_enabled',
    'org.credit_limit_alert',
    'org.aging_alert',
    'org.si_price_editable',
    'org.go_paperless',
    'org.collections_approval',
    'org.delivery_flow_enabled',
    'org.do_allow_no_stock',
    'org.do_void_users_enabled',
    'org.foc_enabled',
    'org.customer_targets_enabled',
    'org.npl_enabled',
    'org.srn_date_editable',
    'org.sri_date_editable',
    'org.doc_review_flow_si',
    'org.si_supervise_flow',
    'org.do_supervise_flow',
    'org.sri_supervise_flow',
    'org.si_print_choice',
    'org.si_aging_footer',
    'org.so_save_prompt',
    'org.so_show_prices',
    'org.sri_reason_required',
    'org.customer_supervise_flow',
    'org.customer_edit_supervise_flow',
    'org.field_location_capture',
    'org.surveyor_location_supervise',
    'org.loc_fix_warning',
    'org.route_guide',
    'org.customer_edit_alert',
    'org.quotation_custom_company',
    'org.cbr_collection_columns',
    'org.show_product_images',
  ]),
  _ToggleGroup('Field ordering', Icons.tablet_android_outlined, [
    'org.field_show_stock',
    'org.field_block_out_of_stock',
    'org.field_spec_grids',
    'org.field_order_in_packs',
    'org.field_free_pick',
    'org.field_repeat_last',
  ]),
  _ToggleGroup('Purchase & GRN', Icons.shopping_cart_outlined, [
    'org.po_approval_required',
    'org.po_reject_notify',
    'org.po_show_stock_consumption',
    'org.po_fg_stock',
    'org.pi_updates_cost_price',
    'org.pi_auto_purchase_discount',
    'org.pri_price_editable',
    'org.doc_review_flow_pi',
    'org.doc_review_flow_pri',
    'org.pi_supervise_flow',
    'org.grn_supervise_flow',
    'org.grn_print_labels',
  ]),
  _ToggleGroup('Manufacturing', Icons.precision_manufacturing_outlined, [
    'org.job_card_price_restrict',
    'org.ask_labels_after_production',
    'org.job_ack_flow',
    'org.job_ack_skip_admin',
    'org.production_updates_cost_price',
    'feature.qc_station',
    'org.bom_supervise_flow',
    'org.claim_supervise_flow',
    'org.damage_approve_flow',
    'org.damage_supervise_flow',
  ]),
  _ToggleGroup('Inventory & Products', Icons.inventory_2_outlined, [
    'org.transfer_alert_skip_admin',
    'org.processor_overdue_reminder',
    'org.consignment_enabled',
    'org.batch_tracking',
    'org.count_live',
    'org.count_approvers_on',
    'org.count_supervisors_on',
    'org.count_recount_required',
    'org.count_reason_required',
    'org.count_schedule_on',
    'org.hide_main_groups_by_branch',
    'org.product_supervise_flow',
  ]),
  _ToggleGroup('Financials', Icons.account_balance_outlined, [
    'org.jv_supervise_flow',
    'org.jv_approve_flow',
    'org.jv_void_flow',
    'org.dupref_supervise_flow',
    'org.pa_approval_enabled',
    'org.pa_signatures',
    'org.pa_approval_watermark',
  ]),
  _ToggleGroup('Menu & Appearance', Icons.view_sidebar_outlined, [
    'org.menu_rail',
  ]),
  _ToggleGroup('Documents & Printing', Icons.description_outlined, [
    'org.time_24h',
    'org.show_org_name_sales',
    'org.show_org_name_purchase',
    'org.voucher_dates_editable',
  ]),
  _ToggleGroup('Alerts, Data & Assets', Icons.notifications_active_outlined, [
    'org.asset_maintenance_reminder',
    'org.asset_custodian_reminder',
    'org.asset_supervise_flow',
    'org.asset_suggest_flow',
    'org.compliance_reminders',
    'org.backup_enabled',
    'org.float_alerts',
  ]),
  _ToggleGroup('Logistics & Fleet', Icons.local_shipping_outlined, [
    'org.fleet_alerts',
    'org.fleet_scan_start',
    'org.pod_photo_optional',
    'org.dua_safar',
  ]),
  _ToggleGroup('App Updates', Icons.system_update_outlined, [
    'org.web_update_prompt',
    'org.app_update_banner',
  ]),
  _ToggleGroup('Reimbursements', Icons.receipt_long_outlined, [
    'org.reimb_rate_print',
    'org.reimb_allowance_print',
    'org.reimb_approvals',
    'org.reimb_payers_only',
  ]),
  _ToggleGroup('HR & Attendance', Icons.badge_outlined, [
    'org.web_checkin',
    'org.closing_report_enabled',
    'org.closing_report_review_extra',
  ]),
  _ToggleGroup('Assistant', Icons.hub_outlined, [
    'org.station_master_enabled',
  ]),
  _ToggleGroup('Schemes & Offers', Icons.local_offer_outlined, [
    'org.schemes_enabled',
  ]),
  _ToggleGroup('Intelligence & Surveys', Icons.travel_explore_outlined, [
    'org.intel_delete_access',
    'org.intel_autopilot',
    'org.audit_location_tracking',
    'org.auditor_group_scope',
  ]),
];

/// Mutually-exclusive toggle pairs: a voucher can have a Supervision flow OR an
/// Approval/review flow, never both. Turning one on prompts to turn the other
/// off. Symmetric — each key lists its partner.
const Map<String, String> _exclusiveToggles = {
  'org.damage_approve_flow': 'org.damage_supervise_flow',
  'org.damage_supervise_flow': 'org.damage_approve_flow',
  'org.jv_supervise_flow': 'org.jv_approve_flow',
  'org.jv_approve_flow': 'org.jv_supervise_flow',
  'org.si_supervise_flow': 'org.doc_review_flow_si',
  'org.doc_review_flow_si': 'org.si_supervise_flow',
  'org.pi_supervise_flow': 'org.doc_review_flow_pi',
  'org.doc_review_flow_pi': 'org.pi_supervise_flow',
};

/// Bumped whenever any setting on this page (or an on-screen settings modal
/// built from it) is saved, so the modal knows whether something changed.
final ValueNotifier<int> adminSettingsChangeTick = ValueNotifier<int>(0);

String _toggleTitle(String key) {
  for (final t in _toggles) { if (t.key == key) return t.title; }
  return key;
}

class ErpAdminSettingsScreen extends ConsumerStatefulWidget {
  /// Full page when null. When set, renders only these settings (same cards,
  /// same saving and rules) for an on-screen settings modal.
  final List<String>? onlyKeys;

  /// Extra non-toggle items for the modal:
  ///   'serious.block_negative_stock', 'serious.block_zero_cost_receipt',
  ///   'footer.<app_config key>', 'ledger.customer', 'ledger.supplier',
  ///   'payroll', 'hidden_groups', 'collection_approvers'.
  final List<String> extras;

  const ErpAdminSettingsScreen({super.key, this.onlyKeys, this.extras = const []});

  @override
  ConsumerState<ErpAdminSettingsScreen> createState() =>
      _ErpAdminSettingsScreenState();
}

class _ErpAdminSettingsScreenState
    extends ConsumerState<ErpAdminSettingsScreen> {
  final Map<String, bool> _values = {};
  final Map<String, TextEditingController> _numCtrls = {};
  final Map<String, TextEditingController> _textCtrls = {};
  final Map<String, String> _branchValues = {}; // branch-picker companions ('all' or branch id)
  final Map<String, String> _choiceValues = {}; // one-of-several companions
  final Map<String, Set<String>> _userValues = {}; // user multi-select companions
  List<Map<String, dynamic>> _branches = [];
  List<Map<String, dynamic>> _orgUsers = [];
  List<Map<String, dynamic>> _orgAccounts = []; // {id, name: 'code · name', role: ''}
  List<Map<String, dynamic>> _roster(_UsersField u) => u.accounts
      ? _orgAccounts
      : (u.roles == null ? _orgUsers : _orgUsers.where((x) => u.roles!.contains('${x['role']}')).toList());
  final Set<String> _saving = {};
  bool _loading = true;
  bool _backupRunning = false;
  final _driveKey = GlobalKey<_DriveBackupPanelState>();
  // UI: search + collapsible sections.
  final TextEditingController _searchCtrl = TextEditingController();
  String _search = '';
  final Set<String> _collapsedGroups = {}; // section titles currently collapsed
  bool _blockNegStock = false; // inventory_settings.block_negative_stock (Serious Zone)
  bool _blockZeroCostReceipt = false; // inventory_settings.block_zero_cost_receipt (Serious Zone)
  bool _savingSerious = false;
  bool _savingSerious2 = false;

  @override
  void initState() {
    super.initState();
    for (final t in _toggles) {
      if (t.number != null) {
        _numCtrls[t.number!.key] =
            TextEditingController(text: t.number!.defaultValue.toString());
      }
      if (t.text != null) {
        _textCtrls[t.text!.key] = TextEditingController();
      }
      for (final x in t.moreTexts) { _textCtrls[x.key] = TextEditingController(); }
    }
    // Start with every section collapsed — a clean overview the admin can
    // expand into, instead of one long wall of switches.
    _collapsedGroups.addAll([for (final g in _toggleGroupsOrder) g.title]);
    _collapsedGroups.add('Other');
    _load();
  }

  @override
  void dispose() {
    for (final c in _numCtrls.values) {
      c.dispose();
    }
    for (final c in _textCtrls.values) {
      c.dispose();
    }
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) {
      setState(() => _loading = false);
      return;
    }
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('key, value')
          .eq('org_id', orgId);
      final cfg = <String, String>{};
      for (final r in rows as List) {
        cfg[r['key'] as String] = r['value'] as String? ?? '';
      }
      // Branch roster for any branch-picker companions.
      List<Map<String, dynamic>> branches = [];
      try {
        branches = List<Map<String, dynamic>>.from(await Supabase.instance.client
            .from('branches')
            .select('id, name')
            .eq('org_id', orgId)
            .order('name'));
      } catch (_) {}
      // User roster for any user multi-select companions.
      List<Map<String, dynamic>> orgUsers = [];
      try {
        orgUsers = List<Map<String, dynamic>>.from(await Supabase.instance.client
            .from('users')
            .select('id, name, role')
            .eq('org_id', orgId).or('role.is.null,role.neq.retailer')
            .order('name'));
      } catch (_) {}
      // Chart of accounts for any account multi-select companions.
      List<Map<String, dynamic>> orgAccounts = [];
      try {
        final acc = await Supabase.instance.client
            .from('chart_of_accounts')
            .select('id, code, name')
            .eq('org_id', orgId)
            .order('code');
        orgAccounts = [
          for (final a in acc as List)
            {
              'id': a['id'],
              'name': [a['code'], a['name']]
                  .where((x) => x != null && '$x'.trim().isNotEmpty)
                  .join(' · '),
              'role': '',
            }
        ];
      } catch (_) {}
      // Serious Zone: negative-stock guard lives on inventory_settings.
      bool blockNeg = false;
      bool blockZeroCost = false;
      try {
        final invs = await Supabase.instance.client
            .from('inventory_settings')
            .select('block_negative_stock, block_zero_cost_receipt')
            .eq('org_id', orgId)
            .maybeSingle();
        blockNeg = (invs?['block_negative_stock'] as bool?) ?? false;
        blockZeroCost = (invs?['block_zero_cost_receipt'] as bool?) ?? false;
      } catch (_) {}
      setState(() {
        _branches = branches;
        _orgUsers = orgUsers;
        _orgAccounts = orgAccounts;
        _blockNegStock = blockNeg;
        _blockZeroCostReceipt = blockZeroCost;
        for (final t in _toggles) {
          _values[t.key] =
              cfg.containsKey(t.key) ? cfg[t.key] == 'true' : t.defaultOn;
          final n = t.number;
          if (n != null) {
            final stored = cfg[n.key];
            if (stored != null && stored.trim().isNotEmpty) {
              _numCtrls[n.key]!.text = stored.trim();
            }
          }
          for (final x in t.moreTexts) {
            final sv = cfg[x.key];
            if (sv != null) _textCtrls[x.key]!.text = sv;
          }
          final tx = t.text;
          if (tx != null) {
            final storedT = cfg[tx.key];
            if (storedT != null) {
              _textCtrls[tx.key]!.text = storedT;
            }
          }
          final b = t.branch;
          if (b != null) {
            final storedB = cfg[b.key]?.trim();
            // Fall back to 'all' if unset or the stored branch no longer exists.
            final valid = storedB != null &&
                (storedB == 'all' ||
                    branches.any((br) => br['id'] == storedB));
            _branchValues[b.key] = valid ? storedB : 'all';
          }
          for (final ch in [if (t.choice != null) t.choice!, ...t.moreChoices]) {
            final v = cfg[ch.key]?.trim();
            _choiceValues[ch.key] = (v != null && ch.options.any((o) => o.$1 == v)) ? v : ch.defaultValue;
          }
          final u = t.users;
          if (u != null) {
            final storedU = cfg[u.key]?.trim() ?? '';
            _userValues[u.key] = storedU.isEmpty
                ? <String>{}
                : storedU
                    .split(',')
                    .map((s) => s.trim())
                    .where((s) => s.isNotEmpty)
                    .toSet();
          }
        }
        _loading = false;
      });
    } catch (_) {
      setState(() {
        for (final t in _toggles) {
          _values[t.key] = false;
        }
        _loading = false;
      });
    }
  }

  Future<void> _persist(String key, String value) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    await Supabase.instance.client.from('app_config').upsert({
      'key': key,
      'value': value,
      'org_id': orgId,
    }, onConflict: 'key,org_id,branch_id');
    if (key == 'org.batch_tracking') ref.invalidate(batchTrackingEnabledProvider);
    if (key == ErpLook.key) ref.invalidate(erpModernLookProvider);
    adminSettingsChangeTick.value++;
  }

  Future<void> _setSeriousFlag(String column, bool v) async {
    final orgId = ref.read(currentUserProvider)?.orgId;
    if (orgId == null) return;
    final neg = column == 'block_negative_stock';
    setState(() {
      if (neg) { _blockNegStock = v; _savingSerious = true; }
      else { _blockZeroCostReceipt = v; _savingSerious2 = true; }
    });
    try {
      await Supabase.instance.client
          .from('inventory_settings')
          .update({column: v}).eq('org_id', orgId);
      adminSettingsChangeTick.value++;
    } catch (e) {
      if (!mounted) return;
      setState(() { if (neg) {
        _blockNegStock = !v;
      } else {
        _blockZeroCostReceipt = !v;
      } });
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Could not save: $e')));
    } finally {
      if (mounted) {
        setState(() { if (neg) {
        _savingSerious = false;
      } else {
        _savingSerious2 = false;
      } });
      }
    }
  }

  Widget _seriousToggle(String title, String subtitle, bool value, bool saving,
      ValueChanged<bool> onChanged) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const SizedBox(height: 8),
            Text(title, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(subtitle,
                style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary, height: 1.35)),
            const SizedBox(height: 8),
          ]),
        ),
        const SizedBox(width: 16),
        if (saving)
          const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
        else
          Switch(value: value, activeColor: AppTheme.danger, onChanged: onChanged),
      ]),
    );
  }

  Widget _seriousZone({Set<String>? only}) {
    final showNeg = only == null || only.contains('block_negative_stock');
    final showZero = only == null || only.contains('block_zero_cost_receipt');
    return Container(
      constraints: const BoxConstraints(maxWidth: 760),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(top: 2, bottom: 8),
          child: Row(children: [
            const Icon(Icons.warning_amber_rounded, size: 16, color: AppTheme.danger),
            const SizedBox(width: 8),
            Text('SERIOUS ZONE',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800,
                    color: AppTheme.danger, letterSpacing: 0.6)),
          ]),
        ),
        Container(
          decoration: BoxDecoration(
            color: AppTheme.danger.withOpacity(0.04),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppTheme.danger.withOpacity(0.35)),
          ),
          child: Column(children: [
            if (showNeg) _seriousToggle(
              'Block negative stock',
              'When ON, the system refuses any sale, issue, or production that would '
              'drive a product below zero stock at a branch — it asks you to post the '
              'receipt first. This prevents the negative cost layers that corrupt '
              'inventory valuation. Turn this on only AFTER cleaning up existing '
              'negative stock (Inventory Integrity), otherwise day-to-day postings '
              'that rely on overselling will be blocked.',
              _blockNegStock, _savingSerious,
              (v) => _setSeriousFlag('block_negative_stock', v),
            ),
            if (showNeg && showZero) const Divider(height: 1, color: AppTheme.border),
            if (showZero) _seriousToggle(
              'Block zero-cost receipts (GRN)',
              'When ON, a Goods Receipt refuses any non-consignment line that has no '
              'unit cost on the purchase order or the product — the buyer must enter a '
              'cost before receiving. This stops zero-cost inventory layers at the '
              'source, which are what corrupt product valuation and production costing. '
              'Consignment items are exempt.',
              _blockZeroCostReceipt, _savingSerious2,
              (v) => _setSeriousFlag('block_zero_cost_receipt', v),
            ),
          ]),
        ),
        const SizedBox(height: 18),
      ]),
    );
  }

  Future<void> _backupNow() async {
    setState(() => _backupRunning = true);
    try {
      final res = await Supabase.instance.client.functions.invoke('daily-backup',
          body: {'org_id': ref.read(currentUserProvider)?.orgId});
      final data = res.data;
      final ok = res.status == 200 && data is Map && data['ok'] == true;
      String msg;
      if (ok) {
        final results = (data['results'] as List?) ?? [];
        if (results.isEmpty) {
          msg = 'No recipients set — add a backup email above and try again.';
        } else {
          final r = results.first as Map;
          final drive = '${r['drive'] ?? ''}';
          final driveNote = drive.isEmpty
              ? ''
              : drive.startsWith('ok')
                  ? ' Saved to Google Drive.'
                  : drive == 'needs_reconnect'
                      ? ' Google Drive needs reconnecting.'
                      : ' Google Drive upload failed.';
          switch (r['status']) {
            case 'sent':
              msg = 'Backup emailed — ${r['tables']} tables, ${r['mb']} MB, to ${r['recipients']} recipient(s).$driveNote';
              break;
            case 'too_large':
              msg = 'Backup built but too large to email (${r['mb']} MB).$driveNote';
              break;
            case 'drive':
              msg = 'Backup saved to Google Drive — ${r['tables']} tables, ${r['mb']} MB.';
              break;
            case 'drive_failed':
              msg = 'Backup could not be saved to Google Drive.$driveNote';
              break;
            default:
              msg = 'Backup skipped — tick where to send it and add recipients or connect Google Drive.';
          }
          _driveKey.currentState?.reload();
        }
      } else {
        final err = (data is Map ? data['error'] : null) ?? 'status ${res.status}';
        msg = 'Backup failed: $err';
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Backup failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _backupRunning = false);
    }
  }

  Future<void> _setToggle(String key, bool val) async {
    // Auto Pilot off: keep what it filled in, or go back to surveys only.
    if (key == 'org.intel_autopilot' && !val && (_values[key] ?? false)) {
      final choice = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Turn off Auto Pilot?'),
          content: const Text(
              'Placements picked up from sales invoices will stop counting and scores go back '
              'to surveys only.\n\nOr keep the current Auto Pilot placements: they are saved as '
              '"Auto Pilot (kept)" entries dated today, and a later survey can still change them.'),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(), child: const Text('Cancel')),
            OutlinedButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop('keep'), child: const Text('Keep current placements')),
            ElevatedButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop('revert'), child: const Text('Go back to surveys only')),
          ],
        ),
      );
      if (choice == null) { if (mounted) setState(() {}); return; }
      if (choice == 'keep') {
        try {
          final n = await Supabase.instance.client.rpc('intel_autopilot_keep',
              params: {'p_org': ref.read(currentUserProvider)?.orgId});
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Kept $n Auto Pilot placements.')));
          }
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not keep the placements', e))));
            setState(() {});
          }
          return; // leave Auto Pilot on so nothing is lost
        }
      }
    }
    // Mutual exclusion: a voucher's Supervision and Approval/review flows can't
    // both be on. Turning one on prompts to turn its partner off.
    final partner = _exclusiveToggles[key];
    if (val && partner != null && (_values[partner] ?? false)) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Switch review mode?'),
          content: Text(
              '“${_toggleTitle(key)}” and “${_toggleTitle(partner)}” can’t both be on '
              '— they are two versions of the same review workflow. Turning this on '
              'will turn OFF “${_toggleTitle(partner)}”. Continue?'),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(false), child: const Text('Cancel')),
            ElevatedButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(true), child: const Text('Turn on & switch')),
          ],
        ),
      );
      if (ok != true) { if (mounted) setState(() {}); return; } // leave switch off
      // Turn the partner off first.
      setState(() { _values[partner] = false; _saving.add(partner); });
      try { await _persist(partner, 'false'); } catch (_) {}
      finally { if (mounted) setState(() => _saving.remove(partner)); }
    }
    setState(() {
      _values[key] = val;
      _saving.add(key);
    });
    try {
      await _persist(key, val.toString());
      if (key == 'org.time_24h') {
        OrgTimeFormat.use24 = val; // this browser at once; others on reload
        ref.invalidate(orgTimeFormatProvider);
      }
      if (key == 'org.menu_rail') ref.invalidate(menuTemplateProvider); // menu restyles at once here
    } catch (e) {
      if (mounted) {
        setState(() => _values[key] = !val); // revert on failure
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Save failed: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving.remove(key));
    }
  }

  Future<void> _saveNumber(_NumberField n) async {
    final raw = _numCtrls[n.key]!.text.trim();
    final num? parsed = n.decimal ? num.tryParse(raw) : int.tryParse(raw);
    final num clean0 = (parsed == null || parsed < 0) ? n.defaultValue : parsed;
    // Decimals keep up to 2 places; "12.0" is stored as "12".
    final num clean = n.decimal
        ? (clean0 == clean0.roundToDouble() ? clean0.round() : double.parse(clean0.toStringAsFixed(2)))
        : clean0;
    // Normalize the field to the cleaned value.
    if (_numCtrls[n.key]!.text != clean.toString()) {
      _numCtrls[n.key]!.text = clean.toString();
    }
    setState(() => _saving.add(n.key));
    try {
      await _persist(n.key, clean.toString());
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Save failed: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving.remove(n.key));
    }
  }

  Widget _numberRow(_NumberField n) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: Row(
        children: [
          Text(n.label,
              style: const TextStyle(
                  fontSize: 12.5, color: AppTheme.textSecondary)),
          const SizedBox(width: 12),
          SizedBox(
            width: 90,
            child: TextField(
              controller: _numCtrls[n.key],
              keyboardType: n.decimal ? const TextInputType.numberWithOptions(decimal: true) : TextInputType.number,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13),
              decoration: const InputDecoration(
                isDense: true,
                contentPadding:
                    EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => _saveNumber(n),
              onTapOutside: (_) {
                FocusManager.instance.primaryFocus?.unfocus();
                _saveNumber(n);
              },
            ),
          ),
          if (n.suffix.isNotEmpty) ...[
            const SizedBox(width: 8),
            Text(n.suffix,
                style: const TextStyle(
                    fontSize: 12.5, color: AppTheme.textSecondary)),
          ],
          if (_saving.contains(n.key)) ...[
            const SizedBox(width: 10),
            const SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(strokeWidth: 2)),
          ],
        ],
      ),
    );
  }

  Future<void> _saveText(_TextSetting t) async {
    final val = _textCtrls[t.key]!.text.trim();
    setState(() => _saving.add(t.key));
    try {
      await _persist(t.key, val);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Save failed: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving.remove(t.key));
    }
  }

  Widget _textRow(_TextSetting t) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Text(t.label,
                style: const TextStyle(
                    fontSize: 12.5, color: AppTheme.textSecondary)),
            if (_saving.contains(t.key)) ...[
              const SizedBox(width: 10),
              const SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(strokeWidth: 2)),
            ],
          ]),
          const SizedBox(height: 6),
          TextField(
            controller: _textCtrls[t.key],
            maxLines: 2,
            style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(
              isDense: true,
              hintText: t.hint,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              border: const OutlineInputBorder(),
            ),
            onSubmitted: (_) => _saveText(t),
            onTapOutside: (_) {
              FocusManager.instance.primaryFocus?.unfocus();
              _saveText(t);
            },
          ),
        ],
      ),
    );
  }

  Future<void> _saveBranch(_BranchField b, String value) async {
    final old = _branchValues[b.key] ?? 'all';
    setState(() {
      _branchValues[b.key] = value;
      _saving.add(b.key);
    });
    try {
      await _persist(b.key, value);
    } catch (e) {
      if (mounted) {
        setState(() => _branchValues[b.key] = old); // revert on failure
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Save failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _saving.remove(b.key));
    }
  }

  Future<void> _saveChoice(_ChoiceField c, String value) async {
    final old = _choiceValues[c.key] ?? c.defaultValue;
    setState(() { _choiceValues[c.key] = value; _saving.add(c.key); });
    try {
      await _persist(c.key, value);
      if (c.key == 'org.menu_template') ref.invalidate(menuTemplateProvider);
    } catch (e) {
      if (mounted) {
        setState(() => _choiceValues[c.key] = old);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e))));
      }
    } finally {
      if (mounted) setState(() => _saving.remove(c.key));
    }
  }

  Widget _choiceRow(_ChoiceField c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Flexible(child: Text(c.label, style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary))),
          if (_saving.contains(c.key)) ...[
            const SizedBox(width: 10),
            const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2)),
          ],
        ]),
        const SizedBox(height: 6),
        DropdownButtonFormField<String>(
          value: _choiceValues[c.key] ?? c.defaultValue,
          isExpanded: true,
          style: const TextStyle(fontSize: 13, color: AppTheme.textPrimary),
          decoration: const InputDecoration(isDense: true,
              contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8), border: OutlineInputBorder()),
          items: [for (final o in c.options) DropdownMenuItem(value: o.$1, child: Text(o.$2))],
          onChanged: (v) { if (v != null) _saveChoice(c, v); },
        ),
      ]),
    );
  }

  Widget _branchRow(_BranchField b) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Flexible(
              child: Text(b.label,
                  style: const TextStyle(
                      fontSize: 12.5, color: AppTheme.textSecondary)),
            ),
            if (_saving.contains(b.key)) ...[
              const SizedBox(width: 10),
              const SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(strokeWidth: 2)),
            ],
          ]),
          const SizedBox(height: 6),
          DropdownButtonFormField<String>(
            value: _branchValues[b.key] ?? 'all',
            isExpanded: true,
            style: const TextStyle(fontSize: 13, color: AppTheme.textPrimary),
            decoration: const InputDecoration(
              isDense: true,
              contentPadding:
                  EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              border: OutlineInputBorder(),
            ),
            items: [
              const DropdownMenuItem(
                  value: 'all', child: Text('All branches (combined)')),
              for (final br in _branches)
                DropdownMenuItem(
                    value: br['id'] as String, child: Text('${br['name']}')),
            ],
            onChanged: (v) {
              if (v != null) _saveBranch(b, v);
            },
          ),
        ],
      ),
    );
  }

  Future<void> _saveUsers(_UsersField u, Set<String> ids) async {
    final old = Set<String>.from(_userValues[u.key] ?? {});
    setState(() {
      _userValues[u.key] = ids;
      _saving.add(u.key);
    });
    try {
      await _persist(u.key, ids.join(','));
    } catch (e) {
      if (mounted) {
        setState(() => _userValues[u.key] = old);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Save failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _saving.remove(u.key));
    }
  }

  Future<void> _pickUsers(_UsersField u) async {
    final sel = Set<String>.from(_userValues[u.key] ?? {});
    final picked = await showDialog<Set<String>>(
      context: context,
      builder: (ctx) {
        final searchCtrl = TextEditingController();
        return StatefulBuilder(builder: (ctx, setD) {
          final q = searchCtrl.text.trim().toLowerCase();
          final matches = q.isEmpty
              ? _roster(u)
              : _roster(u)
                  .where((us) => matchesQuery('${us['name'] ?? ''}', q))
                  .toList();
          return AlertDialog(
            title: Text(u.label,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            content: SizedBox(
              width: 380,
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: searchCtrl,
                      autofocus: true,
                      decoration: InputDecoration(
                          hintText: u.accounts ? 'Search account...' : 'Search user...',
                          isDense: true,
                          prefixIcon: const Icon(Icons.search, size: 18),
                          border: const OutlineInputBorder()),
                      onChanged: (_) => setD(() {}),
                    ),
                    const SizedBox(height: 8),
                    Flexible(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 320),
                        child: ListView(shrinkWrap: true, children: [
                          for (final us in matches)
                            CheckboxListTile(
                              dense: true,
                              controlAffinity: ListTileControlAffinity.leading,
                              title: Text(us['name'] as String? ?? '-',
                                  style: const TextStyle(fontSize: 13.5)),
                              subtitle: u.accounts ? null : Text('${us['role'] ?? ''}',
                                  style: const TextStyle(fontSize: 11)),
                              value: sel.contains(us['id']),
                              onChanged: (v) => setD(() {
                                if (v == true) {
                                  sel.add(us['id'] as String);
                                } else {
                                  sel.remove(us['id']);
                                }
                              }),
                            ),
                          if (matches.isEmpty)
                            const Padding(
                                padding: EdgeInsets.all(20),
                                child: Text('No matches.',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                        fontSize: 13, color: Colors.grey))),
                        ]),
                      ),
                    ),
                  ]),
            ),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Cancel')),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, sel),
                  child: Text('Apply (${sel.length})')),
            ],
          );
        });
      },
    );
    if (picked != null) _saveUsers(u, picked);
  }

  Widget _usersRow(_UsersField u) {
    final sel = _userValues[u.key] ?? <String>{};
    final names = [
      for (final us in _roster(u))
        if (sel.contains(us['id'])) (us['name'] as String? ?? '-')
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Flexible(
            child: Text(u.label,
                style: const TextStyle(
                    fontSize: 12.5, color: AppTheme.textSecondary)),
          ),
          if (_saving.contains(u.key)) ...[
            const SizedBox(width: 10),
            const SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(strokeWidth: 2)),
          ],
        ]),
        const SizedBox(height: 6),
        Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Expanded(
          child: Text(
            names.isEmpty
                ? (u.accounts ? 'No accounts selected' : (u.emptyText ?? 'No users selected — nobody can edit'))
                : names.join(', '),
            style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: names.isEmpty ? Colors.orange : AppTheme.textPrimary),
            overflow: TextOverflow.ellipsis,
            maxLines: 2,
          ),
        ),
        const SizedBox(width: 10),
        OutlinedButton.icon(
          icon: Icon(u.accounts ? Icons.account_tree_outlined : Icons.group_outlined, size: 16),
          label: Text(sel.isEmpty ? (u.accounts ? 'Select accounts' : 'Select users') : 'Edit (${sel.length})'),
          onPressed: () => _pickUsers(u),
        ),
        ]),
      ],
    ));
  }

  // A single toggle rendered as a self-contained card (for the grid layout).
  // Header: title + description on the left, switch on the right. When ON, any
  // companion field (number / text / branch / users) drops in below a divider.
  /// "Show a sample": a sample alert with the options as they are on the card now (even
  /// if not saved yet): position, time, sound, how many at once. Each press shows the next type.
  void _showFloatingAlertSample() {
    String c(String k, String d) => _choiceValues[k] ?? d;
    FloatingAlertPreview.show(FloatingAlertSettings.fromConfig({
      'org.float_alerts': 'true',
      'org.float_alerts_seconds': _numCtrls['org.float_alerts_seconds']?.text ?? '',
      'org.float_alerts_position': c('org.float_alerts_position', 'top_right'),
      'org.float_alerts_sound': c('org.float_alerts_sound', 'chime'),
      'org.float_alerts_max': c('org.float_alerts_max', '3'),
      'org.float_alerts_hover': c('org.float_alerts_hover', 'pause'),
    }));
  }

  Widget _floatingAlertSampleRow() {
    final chime = (_choiceValues['org.float_alerts_sound'] ?? 'chime') != 'off';
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
      child: Wrap(spacing: 12, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
        OutlinedButton.icon(
          onPressed: _showFloatingAlertSample,
          icon: const Icon(Icons.notifications_active_outlined, size: 16),
          label: const Text('Show a sample', style: TextStyle(fontSize: 12.5)),
        ),
        Text(
          chime && AlertChime.muted
              ? 'Sound is off on this device (speaker button in the bell).'
              : 'Uses the options above, even before they are saved. Press again for the next type.',
          style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary),
        ),
      ]),
    );
  }

  Widget _toggleCard(_AdminToggle t) {
    final on = _values[t.key] ?? false;
    final hasCompanion =
        (on || t.companionWhenOff) && (t.number != null || t.text != null || t.moreTexts.isNotEmpty || t.branch != null || t.users != null || t.choice != null || t.moreChoices.isNotEmpty);
    return Container(
      decoration: BoxDecoration(
        color: on ? AppTheme.primary.withOpacity(0.045) : Colors.white,
        border: Border.all(
            color: on ? AppTheme.primary.withOpacity(0.35) : AppTheme.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(t.title,
                          style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                              height: 1.25)),
                      const SizedBox(height: 5),
                      Text(t.subtitle,
                          style: const TextStyle(
                              fontSize: 12,
                              color: AppTheme.textSecondary,
                              height: 1.35)),
                    ]),
              ),
              const SizedBox(width: 4),
              if (_saving.contains(t.key))
                const Padding(
                  padding: EdgeInsets.only(top: 4, right: 8, left: 4),
                  child: SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                )
              else
                Transform.scale(
                  scale: 0.9,
                  child: Switch(
                    value: on,
                    activeColor: AppTheme.primary,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onChanged: (v) => _setToggle(t.key, v),
                  ),
                ),
            ]),
          ),
          if (hasCompanion) ...[
            const Divider(height: 1, color: AppTheme.border),
            const SizedBox(height: 12),
            if (t.number != null) _numberRow(t.number!),
            if (t.text != null) _textRow(t.text!),
            for (final x in t.moreTexts) _textRow(x),
            if (t.branch != null) _branchRow(t.branch!),
            if (t.users != null) _usersRow(t.users!),
            if (t.choice != null) _choiceRow(t.choice!),
            for (final ch in t.moreChoices) _choiceRow(ch),
          ],
          // Floating alerts: see what the options above give, without waiting for a real one.
          if (on && t.key == 'org.float_alerts') _floatingAlertSampleRow(),
          // Daily backup: where to send it, Google Drive and "Back up now",
          // right here under the toggle.
          if (on && t.key == 'org.backup_enabled') ...[
            const Divider(height: 1, color: AppTheme.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                _DriveBackupPanel(
                  key: _driveKey,
                  orgId: ref.read(currentUserProvider)?.orgId ?? '',
                  isMaster: (() {
                    final r = ref.read(currentUserProvider)?.role;
                    return r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin;
                  })(),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: ElevatedButton.icon(
                    onPressed: _backupRunning ? null : _backupNow,
                    icon: _backupRunning
                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                        : const Icon(Icons.backup_outlined, size: 18),
                    label: Text(_backupRunning ? 'Backing up…' : 'Back up now'),
                    style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, foregroundColor: Colors.white),
                  ),
                ),
              ]),
            ),
          ],
          // Web check-in: the office networks, managed right here.
          if (on && t.key == 'org.web_checkin') ...[
            const Divider(height: 1, color: AppTheme.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: _OfficeNetworks(orgId: ref.read(currentUserProvider)?.orgId ?? ''),
            ),
          ],
          // Smart route guide: what the brief shows, ticked right here.
          if (on && t.key == 'org.route_guide') ...[
            const Divider(height: 1, color: AppTheme.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: _RouteGuideItems(orgId: ref.read(currentUserProvider)?.orgId ?? ''),
            ),
          ],
          // Delivery Orders without stock: which main groups it covers.
          if (on && t.key == 'org.do_allow_no_stock') ...[
            const Divider(height: 1, color: AppTheme.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: _DoNoStockGroupsPanel(orgId: ref.read(currentUserProvider)?.orgId ?? ''),
            ),
          ],
          // Auditor customer groups: picked right here, under the toggle.
          if (on && t.key == 'org.auditor_group_scope') ...[
            const Divider(height: 1, color: AppTheme.border),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: _AuditorGroupsPanel(orgId: ref.read(currentUserProvider)?.orgId ?? '', embedded: true),
            ),
          ],
        ],
      ),
    );
  }

  // The full set of toggles, rendered as module-wise sections. Each section is
  // a collapsible card with an icon, a count of enabled settings, and a chevron.
  // A search box filters toggles by title/description across all sections and
  // auto-expands the matches. Order follows [_toggleGroupsOrder]; any toggle not
  // assigned to a group is collected into a trailing "Other" card.
  // Cards under the toggle list, with the words they answer to in the search box.
  bool get _isMasterRole {
    final r = ref.read(currentUserProvider)?.role;
    return r == WebUserRole.masterAdmin || r == WebUserRole.superAdmin;
  }

  bool get _isAdminRole => _isMasterRole || ref.read(currentUserProvider)?.role == WebUserRole.admin;

  List<(String, Widget)> _panelList() {
    final org = ref.read(currentUserProvider)?.orgId ?? '';
    return [
      if (_isMasterRole) ('fiscal year financial year start month close year books closed through lock period', _FiscalYearPanel(orgId: org)),
      if (_isMasterRole) ('dashboard privacy password protect numbers', _DashboardPasswordPanel(orgId: org)),
      if (_isAdminRole) ('voucher code prefix numbering company short code invoice number TTC UTC', _VoucherCodePanel(orgId: org)),
      if (_isAdminRole) ('receive goods without po grn purchase order direct receiving branch', _GrnDirectPanel(orgId: org)),
      if (_isAdminRole) ('delivery order print columns master pack size qty carton branch', _DoPrintColsPanel(orgId: org, title: 'Delivery Order: extra columns')),
      if (_isAdminRole) ('sales order print columns master pack size qty carton branch', _DoPrintColsPanel(orgId: org, cfgKey: 'org.so_print_cols', title: 'Sales Order: extra columns')),
      if (_isAdminRole) ('sales invoice print columns master pack size qty carton branch', _DoPrintColsPanel(orgId: org, cfgKey: 'org.si_print_cols', title: 'Sales Invoice: extra columns')),
      if (_isAdminRole) ('remarks templates remark standard text sales order delivery invoice', _RemarkTemplatesPanel(orgId: org)),
      ('signatures company stamp user signature approver', SignatureStampSettings(orgId: org, userId: ref.read(currentUserProvider)?.id)),
      ('company logo letterhead print header', CompanyLogoSettings(orgId: org)),
      ('footer notes print documents terms', _FooterNotesPanel(orgId: org)),
      ('ledger messages statement message', _LedgerMessagesPanel(orgId: org)),
      ('beneficiaries investors profit share', OrgBeneficiariesPanel(orgId: org)),
      ('payroll notes salary slip', _PayrollNotesPanel(orgId: org)),
      if (_values['org.collections_approval'] ?? false) ('collection approvers receipts approval', _CollectionApproversPanel(orgId: org)),
      if (_values['org.hide_main_groups_by_branch'] ?? false) ('hidden groups hide main groups branch products', _HiddenGroupsPanel(orgId: org)),
      ('serious zone danger block negative stock zero cost receipt', _seriousZone()),
    ];
  }

  List<Widget> _panelWidgets() {
    final q = _search.trim().toLowerCase();
    return [
      for (final p in _panelList())
        if (q.isEmpty || matchesQuery(p.$1, q)) ...[const SizedBox(height: 16), p.$2],
    ];
  }

  List<Widget> _buildGroupedToggles() {
    final byKey = {for (final t in _toggles) t.key: t};
    final assigned = <String>{};
    final q = _search.trim().toLowerCase();
    final searching = q.isNotEmpty;
    final out = <Widget>[];

    // Module-gated toggles: the processor-overdue reminder only exists where the
    // Manufacturing module is on (it belongs to the processor-locations feature).
    final mfgOn =
        ref.watch(orgModulesProvider).valueOrNull?.contains('production') ?? false;
    bool hidden(_AdminToggle t) =>
        !mfgOn && t.key == 'org.processor_overdue_reminder';

    bool matches(_AdminToggle t) =>
        !hidden(t) && matchesQuery('${t.title} ${t.subtitle}', q);

    void section(String title, IconData icon, List<_AdminToggle> allItems) {
      final items = allItems.where(matches).toList();
      if (items.isEmpty) return;
      final enabled = items.where((t) => _values[t.key] ?? false).length;
      // While searching, everything is force-expanded to reveal matches.
      final collapsed = !searching && _collapsedGroups.contains(title);
      out.add(_sectionCard(title, icon, items, enabled, collapsed));
      out.add(const SizedBox(height: 14));
    }

    for (final g in _toggleGroupsOrder) {
      final items = <_AdminToggle>[];
      for (final k in g.keys) {
        final t = byKey[k];
        if (t != null) {
          items.add(t);
          assigned.add(k);
        }
      }
      section(g.title, g.icon, items);
    }
    final leftover = [
      for (final t in _toggles)
        if (!assigned.contains(t.key)) t
    ];
    section('Other', Icons.tune, leftover);

    final panelHit = searching && _panelList().any((p) => matchesQuery(p.$1, q));
    if (out.isEmpty && searching && !panelHit) {
      out.add(Container(
        constraints: const BoxConstraints(maxWidth: 1040),
        padding: const EdgeInsets.symmetric(vertical: 48),
        alignment: Alignment.center,
        child: Column(children: [
          Icon(Icons.search_off,
              size: 40, color: AppTheme.textSecondary.withOpacity(0.4)),
          const SizedBox(height: 10),
          Text('No settings match "$_search"',
              style: const TextStyle(
                  fontSize: 13.5, color: AppTheme.textSecondary)),
        ]),
      ));
    }
    return out;
  }

  // A single collapsible section card.
  Widget _sectionCard(String title, IconData icon, List<_AdminToggle> items,
      int enabled, bool collapsed) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 1040),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.border),
        boxShadow: [
          BoxShadow(
              color: Colors.black.withOpacity(0.03),
              blurRadius: 10,
              offset: const Offset(0, 3)),
        ],
      ),
      child: Column(children: [
        InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => setState(() {
            if (_collapsedGroups.contains(title)) {
              _collapsedGroups.remove(title);
            } else {
              _collapsedGroups.add(title);
            }
          }),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 13, 12, 13),
            child: Row(children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: AppTheme.primary.withOpacity(0.10),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(icon, size: 20, color: AppTheme.primary),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: const TextStyle(
                              fontSize: 14.5, fontWeight: FontWeight.w700)),
                      const SizedBox(height: 2),
                      Text(
                          '${items.length} setting${items.length == 1 ? '' : 's'}',
                          style: const TextStyle(
                              fontSize: 11.5, color: AppTheme.textSecondary)),
                    ]),
              ),
              if (enabled > 0)
                Container(
                  margin: const EdgeInsets.only(right: 8),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    color: AppTheme.primary.withOpacity(0.10),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text('$enabled on',
                      style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: AppTheme.primary)),
                ),
              AnimatedRotation(
                turns: collapsed ? 0 : 0.5,
                duration: const Duration(milliseconds: 180),
                child: const Icon(Icons.expand_more,
                    color: AppTheme.textSecondary),
              ),
            ]),
          ),
        ),
        if (!collapsed) ...[
          const Divider(height: 1, color: AppTheme.border),
          Padding(
            padding: const EdgeInsets.all(12),
            child: LayoutBuilder(builder: (ctx, c) {
              const spacing = 12.0;
              final cols = c.maxWidth >= 640 ? 2 : 1;
              final itemW = cols == 1
                  ? c.maxWidth
                  : ((c.maxWidth - spacing * (cols - 1)) / cols) - 0.5;
              return Wrap(
                spacing: spacing,
                runSpacing: spacing,
                children: [
                  for (final t in items)
                    SizedBox(width: itemW, child: _toggleCard(t)),
                ],
              );
            }),
          ),
        ],
      ]),
    );
  }

  // On-screen settings modal: only the chosen settings, same cards and rules.
  Widget _embeddedBody() {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 40),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final orgId = ref.read(currentUserProvider)?.orgId ?? '';
    final mfgOn =
        ref.watch(orgModulesProvider).valueOrNull?.contains('production') ?? false;
    final byKey = {for (final t in _toggles) t.key: t};
    final items = <_AdminToggle>[
      for (final k in widget.onlyKeys ?? const <String>[])
        if (byKey[k] != null && (mfgOn || k != 'org.processor_overdue_reminder')) byKey[k]!,
    ];
    final ex = widget.extras;
    final serious = {
      for (final e in ex)
        if (e.startsWith('serious.')) e.substring('serious.'.length)
    };
    final footers = {
      for (final e in ex)
        if (e.startsWith('footer.')) e.substring('footer.'.length)
    };
    final ledger = ex.contains('ledger.customer')
        ? 'customer'
        : (ex.contains('ledger.supplier') ? 'supplier' : null);
    final children = <Widget>[];
    if (items.isNotEmpty) {
      children.add(LayoutBuilder(builder: (ctx, c) {
        const spacing = 12.0;
        final cols = c.maxWidth >= 640 ? 2 : 1;
        final itemW = cols == 1
            ? c.maxWidth
            : ((c.maxWidth - spacing * (cols - 1)) / cols) - 0.5;
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: [
            for (final t in items) SizedBox(width: itemW, child: _toggleCard(t)),
          ],
        );
      }));
    }
    void gap() { if (children.isNotEmpty) children.add(const SizedBox(height: 16)); }
    if (ex.contains('hidden_groups') && (_values['org.hide_main_groups_by_branch'] ?? false)) {
      gap();
      children.add(_HiddenGroupsPanel(orgId: orgId));
    }
    if (footers.isNotEmpty) {
      gap();
      children.add(_FooterNotesPanel(orgId: orgId, only: footers));
    }
    if (ledger != null) {
      gap();
      children.add(_LedgerMessagesPanel(orgId: orgId, only: ledger));
    }
    if (ex.contains('remark_templates')) {
      gap();
      children.add(_RemarkTemplatesPanel(orgId: orgId));
    }
    if (ex.contains('do_print_cols')) {
      gap();
      children.add(_DoPrintColsPanel(orgId: orgId, title: 'Delivery Order: extra columns'));
    }
    if (ex.contains('so_print_cols')) {
      gap();
      children.add(_DoPrintColsPanel(orgId: orgId, cfgKey: 'org.so_print_cols', title: 'Sales Order: extra columns'));
    }
    if (ex.contains('si_print_cols')) {
      gap();
      children.add(_DoPrintColsPanel(orgId: orgId, cfgKey: 'org.si_print_cols', title: 'Sales Invoice: extra columns'));
    }
    if (ex.contains('collection_approvers') && (_values['org.collections_approval'] ?? false)) {
      gap();
      children.add(_CollectionApproversPanel(orgId: orgId));
    }
    if (ex.contains('live_map')) {
      gap();
      children.add(_LiveMapPanel(orgId: orgId));
    }
    if (ex.contains('payroll')) {
      gap();
      children.add(_PayrollNotesPanel(orgId: orgId));
    }
    if (serious.isNotEmpty) {
      gap();
      children.add(_seriousZone(only: serious));
    }
    if (children.isEmpty) {
      children.add(const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Center(child: Text('No settings for this screen.',
            style: TextStyle(fontSize: 13, color: AppTheme.textSecondary))),
      ));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: children);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.onlyKeys != null) return _embeddedBody();
    return Container(
      color: AppTheme.background,
      child: _loading
          ? const Center(child: CircularProgressIndicator())
          : SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Header
                  Row(children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [
                            AppTheme.primary,
                            AppTheme.primary.withOpacity(0.68)
                          ],
                        ),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(Icons.tune, color: Colors.white, size: 24),
                    ),
                    const SizedBox(width: 14),
                    const Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('Admin Settings',
                                style: TextStyle(
                                    fontSize: 24, fontWeight: FontWeight.w800)),
                            SizedBox(height: 2),
                            Text(
                                'Organization-wide controls. Changes apply to all branches and save immediately.',
                                style: TextStyle(
                                    fontSize: 13,
                                    color: AppTheme.textSecondary)),
                          ]),
                    ),
                  ]),
                  const SizedBox(height: 18),
                  _GoLivePanel(orgId: ref.read(currentUserProvider)?.orgId ?? ''),
                  if (ref.read(currentUserProvider)?.role == WebUserRole.admin ||
                      ref.read(currentUserProvider)?.role == WebUserRole.masterAdmin ||
                      ref.read(currentUserProvider)?.role == WebUserRole.superAdmin)
                    _NotificationsEntry(orgId: ref.read(currentUserProvider)?.orgId ?? ''),
                  // Search
                  Container(
                    constraints: const BoxConstraints(maxWidth: 1040),
                    child: TextField(
                      controller: _searchCtrl,
                      onChanged: (v) => setState(() => _search = v),
                      decoration: InputDecoration(
                        hintText: 'Search settings…',
                        prefixIcon: const Icon(Icons.search, size: 20),
                        suffixIcon: _search.isEmpty
                            ? null
                            : IconButton(
                                icon: const Icon(Icons.close, size: 18),
                                onPressed: () {
                                  _searchCtrl.clear();
                                  setState(() => _search = '');
                                },
                              ),
                        isDense: true,
                        filled: true,
                        fillColor: Colors.white,
                        contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 14),
                        border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide:
                                const BorderSide(color: AppTheme.border)),
                        enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide:
                                const BorderSide(color: AppTheme.border)),
                        focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: const BorderSide(
                                color: AppTheme.primary, width: 1.5)),
                      ),
                    ),
                  ),
                  if (_search.isEmpty) ...[
                    const SizedBox(height: 6),
                    Container(
                      constraints: const BoxConstraints(maxWidth: 1040),
                      child: Row(children: [
                        TextButton.icon(
                          onPressed: () =>
                              setState(() => _collapsedGroups.clear()),
                          icon: const Icon(Icons.unfold_more, size: 16),
                          label: const Text('Expand all',
                              style: TextStyle(fontSize: 12.5)),
                          style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 4),
                              minimumSize: Size.zero,
                              tapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap),
                        ),
                        const SizedBox(width: 6),
                        TextButton.icon(
                          onPressed: () => setState(() {
                            _collapsedGroups.addAll(
                                [for (final g in _toggleGroupsOrder) g.title]);
                            _collapsedGroups.add('Other');
                          }),
                          icon: const Icon(Icons.unfold_less, size: 16),
                          label: const Text('Collapse all',
                              style: TextStyle(fontSize: 12.5)),
                          style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 4),
                              minimumSize: Size.zero,
                              tapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap),
                        ),
                      ]),
                    ),
                  ],
                  const SizedBox(height: 16),
                  ..._buildGroupedToggles(),
                  // The cards below the toggle list are searched too: each has its own keywords.
                  ..._panelWidgets(),
                ],
              ),
            ),
    );
  }
}


/// Master-admin-only Fiscal Year card. Lets you set the org's fiscal-year start
/// month (app_config org.fiscal_year_start_month) and close / reopen the books
/// through a date (calls close_fiscal_year / reopen_books, which are themselves
/// server-side gated to master admins). Once closed, no journal entry can be
/// posted or edited with a date inside the locked period. Old records stay fully
/// reportable — this only prevents back-posting into a finalised year.
class _FiscalYearPanel extends StatefulWidget {
  final String orgId;
  const _FiscalYearPanel({required this.orgId});
  @override
  State<_FiscalYearPanel> createState() => _FiscalYearPanelState();
}

class _FiscalYearPanelState extends State<_FiscalYearPanel> {
  static const List<String> _months = [
    'January', 'February', 'March', 'April', 'May', 'June',
    'July', 'August', 'September', 'October', 'November', 'December',
  ];

  int _startMonth = 1; // 1..12
  DateTime? _closedThrough; // null = nothing closed
  bool _loading = true;
  bool _savingMonth = false;
  bool _busy = false; // close/reopen in flight

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('key, value')
          .eq('org_id', widget.orgId)
          .inFilter('key',
              ['org.fiscal_year_start_month', 'org.books_closed_through']);
      int month = 1;
      DateTime? closed;
      for (final r in rows as List) {
        final k = r['key'] as String;
        final v = (r['value'] as String?)?.trim() ?? '';
        if (k == 'org.fiscal_year_start_month') {
          final m = int.tryParse(v);
          if (m != null && m >= 1 && m <= 12) month = m;
        } else if (k == 'org.books_closed_through') {
          closed = DateTime.tryParse(v);
        }
      }
      if (mounted) {
        setState(() {
          _startMonth = month;
          _closedThrough = closed;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  // Fiscal-year window that contains "today", per the start month.
  ({DateTime start, DateTime end}) _currentFy() {
    final now = DateTime.now();
    final startYear =
        now.month >= _startMonth ? now.year : now.year - 1;
    final start = DateTime(startYear, _startMonth, 1);
    final end = DateTime(startYear + 1, _startMonth, 1)
        .subtract(const Duration(days: 1));
    return (start: start, end: end);
  }

  String _fmt(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')} ${_months[d.month - 1].substring(0, 3)} ${d.year}';

  Future<void> _saveMonth(int m) async {
    setState(() {
      _startMonth = m;
      _savingMonth = true;
    });
    try {
      await Supabase.instance.client.from('app_config').upsert({
        'key': 'org.fiscal_year_start_month',
        'value': m.toString(),
        'org_id': widget.orgId,
      }, onConflict: 'key,org_id,branch_id');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Save failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _savingMonth = false);
    }
  }

  Future<void> _closeYear() async {
    final fy = _currentFy();
    // Default the picker to this fiscal year's last day.
    final picked = await showDatePicker(
      context: context,
      initialDate: fy.end,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      helpText: 'Close the books through this date',
    );
    if (picked == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Close the books?'),
        content: Text(
            'No journal entry dated on or before ${_fmt(picked)} will be postable or editable after this. '
            'You can reopen the period later if you need to. Old records stay fully reportable.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          ElevatedButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: ElevatedButton.styleFrom(
                  backgroundColor: AppTheme.primary,
                  foregroundColor: Colors.white),
              child: const Text('Close year')),
        ],
      ),
    );
    if (ok != true) return;
    await _runRpc('close_fiscal_year', {
      'p_org': widget.orgId,
      'p_through':
          '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}',
    });
  }

  Future<void> _reopen() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Reopen the books?'),
        content: const Text(
            'This clears the period lock, allowing entries to be posted into the previously closed period again.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          ElevatedButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Reopen')),
        ],
      ),
    );
    if (ok != true) return;
    // p_through omitted / null -> clears the lock entirely.
    await _runRpc('reopen_books', {'p_org': widget.orgId});
  }

  Future<void> _runRpc(String fn, Map<String, dynamic> params) async {
    setState(() => _busy = true);
    try {
      final res =
          await Supabase.instance.client.rpc(fn, params: params);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(res?.toString() ?? 'Done')));
      }
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final fy = _currentFy();
    return Container(
      constraints: const BoxConstraints(maxWidth: 760),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.border),
      ),
      child: _loading
          ? const Center(
              child: Padding(
                  padding: EdgeInsets.all(12),
                  child: CircularProgressIndicator(strokeWidth: 2)))
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  const Icon(Icons.event_available_outlined,
                      size: 18, color: AppTheme.primary),
                  const SizedBox(width: 8),
                  const Text('Fiscal Year',
                      style: TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w700)),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                        color: AppTheme.primary.withOpacity(0.08),
                        borderRadius: BorderRadius.circular(5)),
                    child: const Text('Master admin',
                        style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.primary)),
                  ),
                ]),
                const SizedBox(height: 4),
                const Text(
                    'Set when your financial year begins, and close a year to lock it against back-posting. '
                    'Closing keeps all old records fully reportable.',
                    style: TextStyle(
                        fontSize: 12.5,
                        color: AppTheme.textSecondary,
                        height: 1.35)),
                const SizedBox(height: 16),

                // Start month
                Row(children: [
                  const SizedBox(
                      width: 150,
                      child: Text('Financial year starts',
                          style: TextStyle(
                              fontSize: 13, fontWeight: FontWeight.w600))),
                  const SizedBox(width: 12),
                  DropdownButton<int>(
                    value: _startMonth,
                    underline: const SizedBox.shrink(),
                    items: [
                      for (int m = 1; m <= 12; m++)
                        DropdownMenuItem(
                            value: m,
                            child: Text(_months[m - 1],
                                style: const TextStyle(fontSize: 13))),
                    ],
                    onChanged: _savingMonth
                        ? null
                        : (v) {
                            if (v != null) _saveMonth(v);
                          },
                  ),
                  if (_savingMonth) ...[
                    const SizedBox(width: 10),
                    const SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 2)),
                  ],
                ]),
                const SizedBox(height: 6),
                Text(
                    'Current fiscal year: ${_fmt(fy.start)} → ${_fmt(fy.end)}',
                    style: const TextStyle(
                        fontSize: 12, color: AppTheme.textSecondary)),

                const Divider(height: 28, color: AppTheme.border),

                // Close status + actions
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Books closed through',
                              style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600)),
                          const SizedBox(height: 3),
                          Row(children: [
                            Icon(
                                _closedThrough == null
                                    ? Icons.lock_open_outlined
                                    : Icons.lock_outline,
                                size: 15,
                                color: _closedThrough == null
                                    ? AppTheme.textSecondary
                                    : AppTheme.danger),
                            const SizedBox(width: 6),
                            Text(
                                _closedThrough == null
                                    ? 'Open — nothing locked'
                                    : _fmt(_closedThrough!),
                                style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: _closedThrough == null
                                        ? AppTheme.textSecondary
                                        : AppTheme.danger)),
                          ]),
                        ],
                      ),
                    ),
                    if (_busy)
                      const Padding(
                        padding: EdgeInsets.only(right: 8),
                        child: SizedBox(
                            width: 16,
                            height: 16,
                            child:
                                CircularProgressIndicator(strokeWidth: 2)),
                      ),
                    if (_closedThrough != null) ...[
                      OutlinedButton(
                          onPressed: _busy ? null : _reopen,
                          child: const Text('Reopen')),
                      const SizedBox(width: 8),
                    ],
                    ElevatedButton.icon(
                      onPressed: _busy ? null : _closeYear,
                      icon: const Icon(Icons.lock_outline, size: 16),
                      label: const Text('Close year…'),
                      style: ElevatedButton.styleFrom(
                          backgroundColor: AppTheme.primary,
                          foregroundColor: Colors.white),
                    ),
                  ],
                ),
              ],
            ),
    );
  }
}

/// Custom panel for the 'org.hide_main_groups_by_branch' toggle: pick a branch,
/// tick the Main Groups to hide for it. Rows are stored in
/// branch_hidden_main_groups (org_id, branch_id, main_group).
class _HiddenGroupsPanel extends StatefulWidget {
  final String orgId;
  const _HiddenGroupsPanel({required this.orgId});
  @override
  State<_HiddenGroupsPanel> createState() => _HiddenGroupsPanelState();
}

class _HiddenGroupsPanelState extends State<_HiddenGroupsPanel> {
  List<Map<String, dynamic>> _branches = [];
  List<String> _groups = [];
  final Map<String, Set<String>> _hidden = {}; // branchId -> hidden main_groups
  String? _branchId;
  bool _loading = true;
  final Set<String> _busy = {}; // "branchId|group" keys currently saving

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    final client = Supabase.instance.client;
    try {
      final branches = await client
          .from('branches')
          .select('id, name')
          .eq('org_id', widget.orgId)
          .eq('is_active', true)
          .order('name');
      final prods = await client
          .from('products')
          .select('product_main_group')
          .eq('org_id', widget.orgId);
      final hidden = await client
          .from('branch_hidden_main_groups')
          .select('branch_id, main_group')
          .eq('org_id', widget.orgId);
      final groups = <String>{};
      for (final pr in prods as List) {
        final g = (pr['product_main_group'] as String?)?.trim();
        if (g != null && g.isNotEmpty) groups.add(g);
      }
      _hidden.clear();
      for (final h in hidden as List) {
        (_hidden[h['branch_id'] as String] ??= <String>{})
            .add(h['main_group'] as String);
      }
      if (!mounted) return;
      setState(() {
        _branches = List<Map<String, dynamic>>.from(branches);
        _groups = groups.toList()..sort();
        _branchId =
            _branches.isNotEmpty ? _branches.first['id'] as String : null;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _setHidden(String branchId, String group, bool hide) async {
    final k = '$branchId|$group';
    setState(() {
      _busy.add(k);
      if (hide) {
        (_hidden[branchId] ??= <String>{}).add(group);
      } else {
        _hidden[branchId]?.remove(group);
      }
    });
    final client = Supabase.instance.client;
    try {
      if (hide) {
        await client.from('branch_hidden_main_groups').upsert({
          'org_id': widget.orgId,
          'branch_id': branchId,
          'main_group': group,
        }, onConflict: 'org_id,branch_id,main_group');
      } else {
        await client
            .from('branch_hidden_main_groups')
            .delete()
            .eq('org_id', widget.orgId)
            .eq('branch_id', branchId)
            .eq('main_group', group);
      }
      adminSettingsChangeTick.value++;
    } catch (e) {
      if (mounted) {
        setState(() {
          if (hide) {
            _hidden[branchId]?.remove(group);
          } else {
            (_hidden[branchId] ??= <String>{}).add(group);
          }
        });
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Save failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _busy.remove(k));
    }
  }

  @override
  Widget build(BuildContext context) {
    final hidden = _branchId == null
        ? const <String>{}
        : (_hidden[_branchId] ?? const <String>{});
    return Container(
      constraints: const BoxConstraints(maxWidth: 760),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Hidden product groups by branch',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          const Text(
            'Pick a branch, then tick the Main Groups to hide from the Products '
            'list while that branch is selected.',
            style: TextStyle(
                fontSize: 12.5, color: AppTheme.textSecondary, height: 1.35),
          ),
          const SizedBox(height: 14),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_branches.isEmpty)
            const Text('No branches found.',
                style: TextStyle(fontSize: 13, color: AppTheme.textSecondary))
          else if (_groups.isEmpty)
            const Text('No product main groups found.',
                style: TextStyle(fontSize: 13, color: AppTheme.textSecondary))
          else ...[
            Row(
              children: [
                const Text('Branch',
                    style: TextStyle(
                        fontSize: 12.5, color: AppTheme.textSecondary)),
                const SizedBox(width: 12),
                DropdownButton<String>(
                  value: _branchId,
                  onChanged: (v) => setState(() => _branchId = v),
                  items: [
                    for (final b in _branches)
                      DropdownMenuItem(
                        value: b['id'] as String,
                        child: Text(b['name'] as String? ?? '-',
                            style: const TextStyle(fontSize: 13)),
                      ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 4),
            for (final g in _groups)
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                activeColor: AppTheme.primary,
                title: Text(g, style: const TextStyle(fontSize: 13)),
                secondary: _busy.contains('$_branchId|$g')
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : null,
                value: hidden.contains(g),
                onChanged: _branchId == null
                    ? null
                    : (v) => _setHidden(_branchId!, g, v ?? false),
              ),
          ],
        ],
      ),
    );
  }
}


/// Customer groups each auditor may work on ('org.auditor_group_scope', SQL
/// 446). Pick an auditor, tick groups. Saved in auditor_customer_groups.
/// Daily backup: where to send it (email / Google Drive), the connected Drive's
/// status, and how long to keep backups there. Connecting, disconnecting and
/// the Drive settings are for master admins only (also enforced on the server).
class _DriveBackupPanel extends StatefulWidget {
  final String orgId;
  final bool isMaster;
  const _DriveBackupPanel({super.key, required this.orgId, required this.isMaster});
  @override
  State<_DriveBackupPanel> createState() => _DriveBackupPanelState();
}

class _DriveBackupPanelState extends State<_DriveBackupPanel> {
  bool _loading = true;
  bool _busy = false;
  Set<String> _targets = {'email'};
  String _keep = '30';
  Map<String, dynamic>? _drive; // null = not connected

  static const _keepOptions = [
    ('7', '7 days'), ('14', '14 days'), ('30', '30 days'), ('90', '90 days'),
    ('180', '180 days'), ('365', '1 year'), ('0', 'Keep all'),
  ];

  @override
  void initState() {
    super.initState();
    reload();
    // Back from Google's sign-in page.
    final h = html.window.location.hash;
    if (h.contains('drive=')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final q = Uri.tryParse(h.substring(h.indexOf('?') < 0 ? h.length : h.indexOf('?')))?.queryParameters ?? {};
        final r = q['drive'];
        final msg = r == 'connected'
            ? 'Google Drive connected — backups will be saved there.'
            : r == 'cancelled'
                ? 'Google Drive was not connected.'
                : 'Google Drive could not be connected. ${q['msg'] ?? ''}';
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
      });
    }
  }

  Future<void> reload() async {
    if (widget.orgId.isEmpty) return;
    final c = Supabase.instance.client;
    try {
      final cfg = await c.from('app_config').select('key, value').eq('org_id', widget.orgId)
          .inFilter('key', ['org.backup_targets', 'org.backup_drive_keep_days']).isFilter('branch_id', null);
      Map<String, dynamic>? drive;
      try {
        final st = await c.rpc('backup_drive_status', params: {'p_org': widget.orgId});
        final list = st as List;
        if (list.isNotEmpty) drive = Map<String, dynamic>.from(list.first as Map);
      } catch (_) {}
      final m = {for (final r in cfg as List) '${r['key']}': '${r['value'] ?? ''}'};
      if (!mounted) return;
      setState(() {
        final t = (m['org.backup_targets'] ?? '').trim();
        _targets = t.isEmpty ? {'email'} : t.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
        final k = (m['org.backup_drive_keep_days'] ?? '').trim();
        _keep = _keepOptions.any((o) => o.$1 == k) ? k : '30';
        _drive = drive;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save(String key, String value) async {
    await Supabase.instance.client.from('app_config').upsert(
        {'key': key, 'value': value, 'org_id': widget.orgId}, onConflict: 'key,org_id,branch_id');
  }

  Future<void> _setTarget(String t, bool on) async {
    final next = {..._targets};
    on ? next.add(t) : next.remove(t);
    setState(() => _targets = next);
    try {
      await _save('org.backup_targets', next.join(','));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e))));
      reload();
    }
  }

  Future<void> _connect() async {
    setState(() => _busy = true);
    try {
      final res = await Supabase.instance.client.functions
          .invoke('drive-oauth', body: {'action': 'start', 'org_id': widget.orgId});
      final url = res.data is Map ? (res.data as Map)['url'] as String? : null;
      if (url == null) {
        final err = res.data is Map ? (res.data as Map)['error'] : null;
        throw err ?? 'Could not start';
      }
      html.window.location.assign(url); // Google sign-in, then back here
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not connect Google Drive: ${_err(e)}')));
      }
    }
  }

  Future<void> _disconnect() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Disconnect Google Drive?'),
        content: const Text('Backups will stop going to Google Drive. Backups already saved there stay in the folder.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.of(ctx, rootNavigator: true).pop(true), child: const Text('Disconnect')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      final res = await Supabase.instance.client.functions
          .invoke('drive-oauth', body: {'action': 'disconnect', 'org_id': widget.orgId});
      if (res.data is Map && (res.data as Map)['ok'] != true) throw (res.data as Map)['error'] ?? 'failed';
      await reload();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not disconnect: ${_err(e)}')));
    }
    if (mounted) setState(() => _busy = false);
  }

  static String _err(Object e) {
    if (e is FunctionException) {
      final d = e.details;
      return '${(d is Map ? d['error'] : d) ?? e.reasonPhrase ?? 'failed'}';
    }
    return '$e';
  }

  String _fmtWhen(dynamic iso) {
    final d = DateTime.tryParse('${iso ?? ''}');
    if (d == null) return '—';
    final l = d.toLocal();
    const m = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final h = l.hour % 12 == 0 ? 12 : l.hour % 12;
    return '${l.day} ${m[l.month - 1]} ${l.year}, $h:${l.minute.toString().padLeft(2, '0')} ${l.hour < 12 ? 'AM' : 'PM'}';
  }

  Widget _chip(String t, Color fg, Color bg) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(10)),
        child: Text(t, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: fg)),
      );

  @override
  Widget build(BuildContext context) {
    final master = widget.isMaster;
    final d = _drive;
    final needsReconnect = d != null && d['status'] == 'needs_reconnect';
    final hasError = d != null && d['status'] == 'error';
    const muted = TextStyle(fontSize: 12.5, color: AppTheme.textSecondary, height: 1.45);
    return Container(
      constraints: const BoxConstraints(maxWidth: 760),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: _loading
          ? const Padding(padding: EdgeInsets.all(12), child: Center(child: CircularProgressIndicator()))
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Send backups to', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              Wrap(spacing: 18, children: [
                Row(mainAxisSize: MainAxisSize.min, children: [
                  Checkbox(value: _targets.contains('email'), onChanged: (v) => _setTarget('email', v ?? false)),
                  const Text('Email', style: TextStyle(fontSize: 13.5)),
                ]),
                Row(mainAxisSize: MainAxisSize.min, children: [
                  Checkbox(
                    value: _targets.contains('drive'),
                    onChanged: master ? (v) => _setTarget('drive', v ?? false) : null,
                  ),
                  const Text('Google Drive', style: TextStyle(fontSize: 13.5)),
                ]),
              ]),
              const Text('Email only works up to about 24 MB — bigger backups go to Google Drive only.', style: muted),
              const SizedBox(height: 14),
              const Text('Google Drive', style: TextStyle(fontSize: 13, color: AppTheme.textSecondary)),
              const SizedBox(height: 6),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: needsReconnect ? const Color(0xFFFFFBF5) : Colors.white,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: needsReconnect ? const Color(0xFFFED7AA) : AppTheme.border),
                ),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Icon(needsReconnect ? Icons.warning_amber_rounded : Icons.folder_outlined,
                        color: needsReconnect ? const Color(0xFFD97706) : AppTheme.textSecondary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: d == null
                          ? const Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text('Not connected', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
                              SizedBox(height: 2),
                              Text('Opstation can only see and manage the backup files it creates — nothing else in your Drive.',
                                  style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
                            ])
                          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                                Text(needsReconnect ? 'Google Drive needs reconnecting' : 'Connected · ${d['google_email'] ?? ''}',
                                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
                                if (needsReconnect)
                                  _chip('Backups are not being saved to Drive', const Color(0xFFB45309), const Color(0xFFFFF7ED))
                                else if (hasError)
                                  _chip('Last upload failed — retried tonight', const Color(0xFFB45309), const Color(0xFFFFF7ED))
                                else
                                  _chip('✓ Working', const Color(0xFF047857), const Color(0xFFECFDF5)),
                              ]),
                              const SizedBox(height: 4),
                              if (needsReconnect)
                                const Text('Google no longer allows Opstation to save to this Drive. Backups are emailed instead when they fit.', style: muted),
                              Text('Folder: ${d['folder_name'] ?? '—'}', style: muted),
                              if (d['last_backup_at'] != null)
                                Text('Last backup: ${_fmtWhen(d['last_backup_at'])} · '
                                    '${(((d['last_backup_bytes'] as num?) ?? 0) / 1048576).toStringAsFixed(1)} MB · '
                                    '${d['last_backup_tables'] ?? 0} tables', style: muted)
                              else
                                const Text('No backup saved to Drive yet — runs tonight, or use Back up now.', style: muted),
                              Text('Connected by ${d['connected_by_name'] ?? '—'} on ${_fmtWhen(d['connected_at'])}', style: muted),
                              if (d['last_file_link'] != null)
                                InkWell(
                                  onTap: () => html.window.open('${d['last_file_link']}', '_blank'),
                                  child: const Padding(
                                    padding: EdgeInsets.only(top: 2),
                                    child: Text('Open last backup in Drive ↗',
                                        style: TextStyle(fontSize: 12.5, color: AppTheme.primary, fontWeight: FontWeight.w600)),
                                  ),
                                ),
                            ]),
                    ),
                    const SizedBox(width: 10),
                    if (master)
                      _busy
                          ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                          : d == null || needsReconnect
                              ? ElevatedButton(onPressed: _connect, child: Text(d == null ? 'Connect Google Drive' : 'Reconnect'))
                              : OutlinedButton(
                                  onPressed: _disconnect,
                                  style: OutlinedButton.styleFrom(foregroundColor: AppTheme.danger),
                                  child: const Text('Disconnect')),
                  ]),
                  if (d != null) ...[
                    const Divider(height: 24),
                    Row(children: [
                      const Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text('Keep backups for', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                          SizedBox(height: 2),
                          Text('Older backup files in this folder are deleted automatically.',
                              style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
                        ]),
                      ),
                      SizedBox(
                        width: 180,
                        child: DropdownButtonFormField<String>(
                          value: _keep,
                          isDense: true,
                          decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(),
                              contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8)),
                          items: [for (final o in _keepOptions) DropdownMenuItem(value: o.$1, child: Text(o.$2, style: const TextStyle(fontSize: 13)))],
                          onChanged: master
                              ? (v) async {
                                  if (v == null) return;
                                  setState(() => _keep = v);
                                  try { await _save('org.backup_drive_keep_days', v); } catch (_) { reload(); }
                                }
                              : null,
                        ),
                      ),
                    ]),
                  ],
                  if (!master) ...[
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(color: const Color(0xFFF1F5F9), borderRadius: BorderRadius.circular(8)),
                      child: const Text('🔒 Only master admins can connect, disconnect or change the Google Drive settings.',
                          style: TextStyle(fontSize: 12.5)),
                    ),
                  ],
                ]),
              ),
            ]),
    );
  }
}

/// Web check-in → office networks (SQL 460). Added while connected to that
/// Wi-Fi; the address is read on the server.
class _OfficeNetworks extends StatefulWidget {
  final String orgId;
  const _OfficeNetworks({required this.orgId});
  @override
  State<_OfficeNetworks> createState() => _OfficeNetworksState();
}

class _OfficeNetworksState extends State<_OfficeNetworks> {
  List<Map<String, dynamic>> _nets = [];
  bool _onListed = false;
  bool _loading = true;
  bool _busy = false;
  String? _error;

  SupabaseClient get _db => Supabase.instance.client;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final r = await _db.rpc('office_networks_list', params: {'p_org': widget.orgId});
      final m = Map<String, dynamic>.from(r as Map);
      if (!mounted) return;
      setState(() {
        _nets = List<Map<String, dynamic>>.from((m['networks'] as List? ?? const []).map((e) => Map<String, dynamic>.from(e as Map)));
        _onListed = m['on_listed'] == true;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() { _loading = false; _error = 'Run SQL 460 first.'; });
    }
  }

  void _snack(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), behavior: SnackBarBehavior.floating));
  }

  Future<void> _add() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Add this network'),
        content: SizedBox(
          width: 380,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Make sure this computer is connected to the office Wi-Fi you want to add.',
                style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: const InputDecoration(labelText: 'Name', hintText: 'e.g. Head Office Wi-Fi', isDense: true, border: OutlineInputBorder()),
              onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('Add')),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    setState(() => _busy = true);
    try {
      await _db.rpc('office_network_add', params: {'p_org': widget.orgId, 'p_name': name});
      _snack('Network added');
      await _load();
    } catch (e) {
      _snack(friendlyError('Could not add the network', e));
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _remove(Map<String, dynamic> n) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove network?'),
        content: Text('People on "${n['name']}" will no longer be able to check in from Opstation.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Remove')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await _db.rpc('office_network_remove', params: {'p_id': n['id']});
      await _load();
    } catch (e) {
      _snack(friendlyError('Could not remove the network', e));
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const LinearProgressIndicator(minHeight: 2);
    if (_error != null) return Text(_error!, style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary));
    String when(dynamic v) {
      final d = DateTime.tryParse('${v ?? ''}');
      return d == null ? '' : ' · ${d.toLocal().day} ${const ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'][d.toLocal().month - 1]}';
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('Office networks', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
      const SizedBox(height: 4),
      if (_nets.isEmpty)
        const Padding(padding: EdgeInsets.symmetric(vertical: 6),
            child: Text('No networks yet — nobody can check in from Opstation until one is added.',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)))
      else
        for (final n in _nets)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0xFFF1F5F9)))),
            child: Row(children: [
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Flexible(child: Text('${n['name'] ?? ''}', style: const TextStyle(fontSize: 13))),
                  if (n['current'] == true) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                      decoration: BoxDecoration(color: const Color(0xFFECFDF5), borderRadius: BorderRadius.circular(999)),
                      child: const Text('You are on this', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Color(0xFF047857))),
                    ),
                  ],
                ]),
                Text('Added by ${n['by'] ?? '—'}${when(n['at'])}', style: const TextStyle(fontSize: 11.5, color: Color(0xFF94A3B8))),
              ])),
              TextButton(onPressed: _busy ? null : () => _remove(n), child: const Text('Remove', style: TextStyle(fontSize: 12))),
            ]),
          ),
      const SizedBox(height: 10),
      OutlinedButton.icon(
        onPressed: _busy || _onListed ? null : _add,
        icon: const Icon(Icons.add, size: 16),
        label: Text(_onListed ? "The network you're on is already added" : "Add the network I'm on now"),
      ),
      const SizedBox(height: 8),
      const Text('Open this while connected to the office Wi-Fi and tap Add. If the internet provider changes the connection, add it again.',
          style: TextStyle(fontSize: 11.5, color: AppTheme.textSecondary)),
    ]);
  }
}

/// Smart route guide → "What to show" (org.route_guide_items).
class _RouteGuideItems extends StatefulWidget {
  final String orgId;
  const _RouteGuideItems({required this.orgId});
  @override
  State<_RouteGuideItems> createState() => _RouteGuideItemsState();
}

class _RouteGuideItemsState extends State<_RouteGuideItems> {
  static const _all = [
    ('missing_skus', 'Missing SKUs', 'Listed Intelligence products not placed at this shop'),
    ('notes', 'Shop notes', 'Added from Customer 360'),
    ('balance', 'Outstanding balance & aging', 'Amount due, how much is over 60 days'),
    ('last_payment', 'Last payment', 'Date and amount'),
    ('order_due', 'Order due', 'Usual gap between orders vs days since the last one'),
    ('not_bought', 'Items not bought lately', 'Regular items missing from recent orders'),
    ('competitors', 'Competitor brands spotted', 'From competitor surveys (last 6 months)'),
    ('offers', 'Offers & schemes', 'Running offers that apply to this shop'),
    ('credit_limit', 'Credit limit', 'When the balance is over the limit'),
    ('visit_pattern', 'Visit pattern', 'Last visit and skipped visits in a row'),
  ];
  Set<String> _on = {'missing_skus', 'notes'};
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final r = await Supabase.instance.client.from('app_config').select('value')
          .eq('org_id', widget.orgId).eq('key', 'org.route_guide_items').isFilter('branch_id', null).maybeSingle();
      final v = '${r?['value'] ?? ''}'.trim();
      if (v.isNotEmpty && mounted) setState(() => _on = v.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet());
    } catch (_) {}
  }

  Future<void> _save(Set<String> next) async {
    setState(() { _on = next; _saving = true; });
    try {
      await Supabase.instance.client.from('app_config').upsert(
          {'key': 'org.route_guide_items', 'value': [for (final a in _all) if (next.contains(a.$1)) a.$1].join(','), 'org_id': widget.orgId},
          onConflict: 'key,org_id,branch_id');
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e))));
    }
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Text('What to show', style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
        TextButton(onPressed: () => _save({for (final a in _all) a.$1}), child: const Text('Tick all', style: TextStyle(fontSize: 12))),
        TextButton(onPressed: () => _save({}), child: const Text('Clear', style: TextStyle(fontSize: 12))),
        if (_saving) const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2)),
      ]),
      for (final a in _all)
        CheckboxListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: _on.contains(a.$1),
          onChanged: (v) => _save(v == true ? {..._on, a.$1} : ({..._on}..remove(a.$1))),
          title: Text(a.$2, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
          subtitle: Text(a.$3, style: const TextStyle(fontSize: 11.5)),
        ),
    ]);
  }
}

class _AuditorGroupsPanel extends StatefulWidget {
  final String orgId;
  final bool embedded; // inside the toggle's card: no frame / heading
  const _AuditorGroupsPanel({required this.orgId, this.embedded = false});
  @override
  State<_AuditorGroupsPanel> createState() => _AuditorGroupsPanelState();
}

class _AuditorGroupsPanelState extends State<_AuditorGroupsPanel> {
  List<Map<String, dynamic>> _auditors = [];
  List<String> _groups = [];
  final Map<String, Set<String>> _ticked = {}; // auditor -> groups
  String? _auditorId;
  bool _loading = true;
  final Set<String> _busy = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    final client = Supabase.instance.client;
    try {
      final auditors = await client
          .from('users')
          .select('id, name')
          .eq('org_id', widget.orgId)
          .eq('role', 'auditor')
          .order('name');
      final groups = <String>{};
      for (var from = 0;; from += 1000) {
        final page = await client
            .from('customers')
            .select('group_name')
            .eq('org_id', widget.orgId)
            .eq('is_active', true)
            .order('id')
            .range(from, from + 999);
        for (final c in page) {
          final g = (c['group_name'] as String?)?.trim();
          if (g != null && g.isNotEmpty) groups.add(g);
        }
        if ((page as List).length < 1000) break;
      }
      final rows = await client
          .from('auditor_customer_groups')
          .select('user_id, group_name')
          .eq('org_id', widget.orgId);
      _ticked.clear();
      for (final r in rows as List) {
        (_ticked['${r['user_id']}'] ??= <String>{}).add('${r['group_name']}');
      }
      // Groups saved earlier but no longer on any customer stay visible.
      for (final s in _ticked.values) {
        groups.addAll(s);
      }
      if (!mounted) return;
      setState(() {
        _auditors = List<Map<String, dynamic>>.from(auditors);
        _groups = groups.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
        _auditorId = _auditors.isNotEmpty ? '${_auditors.first['id']}' : null;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _set(String auditor, String group, bool on) async {
    final k = '$auditor|$group';
    setState(() {
      _busy.add(k);
      if (on) {
        (_ticked[auditor] ??= <String>{}).add(group);
      } else {
        _ticked[auditor]?.remove(group);
      }
    });
    final client = Supabase.instance.client;
    try {
      if (on) {
        await client.from('auditor_customer_groups').upsert({
          'org_id': widget.orgId,
          'user_id': auditor,
          'group_name': group,
        }, onConflict: 'org_id,user_id,group_name');
      } else {
        await client
            .from('auditor_customer_groups')
            .delete()
            .eq('org_id', widget.orgId)
            .eq('user_id', auditor)
            .eq('group_name', group);
      }
      adminSettingsChangeTick.value++;
    } catch (e) {
      if (mounted) {
        setState(() {
          if (on) {
            _ticked[auditor]?.remove(group);
          } else {
            (_ticked[auditor] ??= <String>{}).add(group);
          }
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Save failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _busy.remove(k));
    }
  }

  @override
  Widget build(BuildContext context) {
    final ticked = _auditorId == null ? const <String>{} : (_ticked[_auditorId] ?? const <String>{});
    return Container(
      constraints: const BoxConstraints(maxWidth: 760),
      padding: widget.embedded ? EdgeInsets.zero : const EdgeInsets.all(16),
      decoration: widget.embedded
          ? null
          : BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppTheme.border),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!widget.embedded) ...[
            const Text('Auditor customer groups', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
          ],
          const Text(
            'Pick an auditor, then tick the customer groups they work on. They will see '
            'only shops in these groups. No group ticked = all shops.',
            style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary, height: 1.35),
          ),
          const SizedBox(height: 10),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_auditors.isEmpty)
            const Text('No auditors found. Add a user with the Auditor role first.',
                style: TextStyle(fontSize: 13, color: AppTheme.textSecondary))
          else if (_groups.isEmpty)
            const Text('No customer groups found. Set the Group on your customers first.',
                style: TextStyle(fontSize: 13, color: AppTheme.textSecondary))
          else ...[
            Row(children: [
              const Text('Auditor', style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
              const SizedBox(width: 12),
              DropdownButton<String>(
                value: _auditorId,
                onChanged: (v) => setState(() => _auditorId = v),
                items: [
                  for (final a in _auditors)
                    DropdownMenuItem(
                      value: '${a['id']}',
                      child: Text(
                        '${a['name'] ?? '-'}'
                        '${(_ticked['${a['id']}'] ?? const <String>{}).isEmpty ? '  (all shops)' : '  (${_ticked['${a['id']}']!.length})'}',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                ],
              ),
            ]),
            const SizedBox(height: 4),
            for (final g in _groups)
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                activeColor: AppTheme.primary,
                title: Text(g, style: const TextStyle(fontSize: 13)),
                secondary: _busy.contains('$_auditorId|$g')
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                    : null,
                value: ticked.contains(g),
                onChanged: _auditorId == null ? null : (v) => _set(_auditorId!, g, v ?? false),
              ),
          ],
        ],
      ),
    );
  }
}

/// Footer notes for vouchers, moved here from Operations → Settings and split
/// per voucher type. Each field is stored in app_config (org-scoped):
///   Sales Order            → org.footer_note_so
///   Delivery Order         → org.footer_note_do
///   Sales Invoice          → org.footer_note_si
///   Purchase (PO/GRN/PI)   → org.purchase_footer_note
///   Default (fallback)     → org.voucher_footer_note
/// A sales voucher with its own field left blank falls back to the Default
/// note, so existing orgs keep their current footer until they set a specific
/// one. Each field saves on blur / submit.
class _FooterNoteDef {
  final String key;
  final String label;
  final String help;
  const _FooterNoteDef(this.key, this.label, this.help);
}

const List<_FooterNoteDef> _footerNoteDefs = [
  _FooterNoteDef('org.footer_note_so', 'Sales Order footer note',
      'Printed at the bottom of Sales Order PDFs. Leave blank to use the default note below.'),
  _FooterNoteDef('org.footer_note_do', 'Delivery Order footer note',
      'Printed at the bottom of Delivery Order PDFs. Leave blank to use the default note below.'),
  _FooterNoteDef('org.footer_note_si', 'Sales Invoice footer note',
      'Printed at the bottom of Sales Invoice PDFs. Leave blank to use the default note below.'),
  _FooterNoteDef('org.purchase_footer_note', 'Purchase footer note (PO, GRN, PI)',
      'Printed at the bottom of Purchase Order, GRN and Purchase Invoice PDFs.'),
  _FooterNoteDef('org.voucher_footer_note', 'Default footer note',
      'Used for any sales voucher above whose own note is left blank.'),
];

class _FooterNotesPanel extends StatefulWidget {
  final String orgId;
  final Set<String>? only; // show just these footer keys (on-screen modal)
  const _FooterNotesPanel({required this.orgId, this.only});
  @override
  State<_FooterNotesPanel> createState() => _FooterNotesPanelState();
}

class _FooterNotesPanelState extends State<_FooterNotesPanel> {
  final Map<String, TextEditingController> _ctrls = {};
  final Set<String> _saving = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    for (final d in _footerNoteDefs) {
      _ctrls[d.key] = TextEditingController();
    }
    _load();
  }

  @override
  void dispose() {
    for (final c in _ctrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    try {
      final rows = await Supabase.instance.client
          .from('app_config')
          .select('key, value')
          .eq('org_id', widget.orgId);
      final cfg = <String, String>{};
      for (final r in rows as List) {
        cfg[r['key'] as String] = r['value'] as String? ?? '';
      }
      if (!mounted) return;
      setState(() {
        for (final d in _footerNoteDefs) {
          _ctrls[d.key]!.text = cfg[d.key] ?? '';
        }
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save(_FooterNoteDef d) async {
    if (widget.orgId.isEmpty) return;
    final val = _ctrls[d.key]!.text.trim();
    setState(() => _saving.add(d.key));
    try {
      await Supabase.instance.client.from('app_config').upsert({
        'key': d.key,
        'value': val,
        'org_id': widget.orgId,
      }, onConflict: 'key,org_id,branch_id');
      adminSettingsChangeTick.value++;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Save failed: $e')));
      }
    } finally {
      if (mounted) setState(() => _saving.remove(d.key));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 760),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Voucher footer notes',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          const Text(
            'Set a footer note per voucher type. Each prints at the bottom of '
            'that voucher\'s PDF. Changes save when you tap outside the box.',
            style: TextStyle(
                fontSize: 12.5, color: AppTheme.textSecondary, height: 1.35),
          ),
          const SizedBox(height: 14),
          if (_loading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(child: CircularProgressIndicator()),
            )
          else
            for (final d in _footerNoteDefs)
              if (widget.only == null || widget.only!.contains(d.key))
              Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Text(d.label,
                          style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: AppTheme.textSecondary)),
                      if (_saving.contains(d.key)) ...[
                        const SizedBox(width: 10),
                        const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(strokeWidth: 2)),
                      ],
                    ]),
                    const SizedBox(height: 2),
                    Text(d.help,
                        style: const TextStyle(
                            fontSize: 11.5,
                            color: AppTheme.textSecondary,
                            height: 1.3)),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _ctrls[d.key],
                      maxLines: 2,
                      style: const TextStyle(fontSize: 13),
                      decoration: const InputDecoration(
                        isDense: true,
                        contentPadding:
                            EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        border: OutlineInputBorder(),
                      ),
                      onSubmitted: (_) => _save(d),
                      onTapOutside: (_) {
                        FocusManager.instance.primaryFocus?.unfocus();
                        _save(d);
                      },
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
}


/// Custom message printed at the bottom of the Customer / Supplier ledger PDF
/// and print. Each has its own on/off toggle and message text, stored in
/// app_config (org-scoped):
///   Customer → org.ledger_msg_customer_enabled / org.ledger_msg_customer_text
///   Supplier → org.ledger_msg_supplier_enabled / org.ledger_msg_supplier_text
class _LedgerMessagesPanel extends StatefulWidget {
  final String orgId;
  final String? only; // 'customer' or 'supplier' (on-screen modal); null = both
  const _LedgerMessagesPanel({required this.orgId, this.only});
  @override
  State<_LedgerMessagesPanel> createState() => _LedgerMessagesPanelState();
}

class _LedgerMessagesPanelState extends State<_LedgerMessagesPanel> {
  final _custCtrl = TextEditingController();
  final _supCtrl = TextEditingController();
  bool _custOn = false, _supOn = false;
  bool _custShowName = true, _supShowName = true; // default: show company name
  bool _loading = true;

  @override
  void initState() { super.initState(); _load(); }
  @override
  void dispose() { _custCtrl.dispose(); _supCtrl.dispose(); super.dispose(); }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) { setState(() => _loading = false); return; }
    try {
      final rows = await Supabase.instance.client.from('app_config').select('key, value').eq('org_id', widget.orgId);
      final cfg = <String, String>{};
      for (final r in rows as List) { cfg[r['key'] as String] = r['value'] as String? ?? ''; }
      if (!mounted) return;
      setState(() {
        _custCtrl.text = cfg['org.ledger_msg_customer_text'] ?? '';
        _supCtrl.text = cfg['org.ledger_msg_supplier_text'] ?? '';
        _custOn = (cfg['org.ledger_msg_customer_enabled'] ?? 'false') == 'true';
        _supOn = (cfg['org.ledger_msg_supplier_enabled'] ?? 'false') == 'true';
        _custShowName = (cfg['org.ledger_show_name_customer'] ?? 'true') != 'false';
        _supShowName = (cfg['org.ledger_show_name_supplier'] ?? 'true') != 'false';
        _loading = false;
      });
    } catch (_) { if (mounted) setState(() => _loading = false); }
  }

  Future<void> _set(String key, String value) async {
    if (widget.orgId.isEmpty) return;
    try {
      await Supabase.instance.client.from('app_config').upsert(
        {'key': key, 'value': value, 'org_id': widget.orgId}, onConflict: 'key,org_id,branch_id');
      adminSettingsChangeTick.value++;
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Save failed: $e')));
    }
  }

  Widget _toggleRow(String title, String subtitle, bool on, ValueChanged<bool> onToggle) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(children: [
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppTheme.textSecondary)),
          Text(subtitle, style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary, height: 1.3)),
        ])),
        Switch(value: on, onChanged: onToggle),
      ]),
    );
  }

  Widget _row(String title, bool on, ValueChanged<bool> onToggle, TextEditingController ctrl, VoidCallback onSave) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(title, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppTheme.textSecondary))),
          Switch(value: on, onChanged: onToggle),
        ]),
        if (on) ...[
          const SizedBox(height: 4),
          TextField(
            controller: ctrl, maxLines: 3, style: const TextStyle(fontSize: 13),
            decoration: const InputDecoration(isDense: true, hintText: 'Message shown at the bottom of the ledger',
              contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8), border: OutlineInputBorder()),
            onSubmitted: (_) => onSave(),
            onTapOutside: (_) { FocusManager.instance.primaryFocus?.unfocus(); onSave(); },
          ),
        ],
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: AppTheme.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Ledger messages', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        const Text('A custom note printed at the bottom of the customer / supplier ledger PDF and print. Toggle each on and type its message.',
          style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary, height: 1.35)),
        const SizedBox(height: 14),
        if (_loading) const Padding(padding: EdgeInsets.symmetric(vertical: 16), child: Center(child: CircularProgressIndicator()))
        else ...[
          if (widget.only == null || widget.only == 'customer')
          _toggleRow('Show company name — Customer ledger',
            'When on, the company name prints at the top of the customer ledger PDF / print.',
            _custShowName,
            (v) { setState(() => _custShowName = v); _set('org.ledger_show_name_customer', v ? 'true' : 'false'); }),
          if (widget.only == null || widget.only == 'supplier')
          _toggleRow('Show company name — Supplier ledger',
            'When on, the company name prints at the top of the supplier ledger PDF / print.',
            _supShowName,
            (v) { setState(() => _supShowName = v); _set('org.ledger_show_name_supplier', v ? 'true' : 'false'); }),
          const Divider(height: 20),
          if (widget.only == null || widget.only == 'customer')
          _row('Customer ledger message', _custOn,
            (v) { setState(() => _custOn = v); _set('org.ledger_msg_customer_enabled', v ? 'true' : 'false'); },
            _custCtrl, () => _set('org.ledger_msg_customer_text', _custCtrl.text.trim())),
          if (widget.only == null || widget.only == 'supplier')
          _row('Supplier ledger message', _supOn,
            (v) { setState(() => _supOn = v); _set('org.ledger_msg_supplier_enabled', v ? 'true' : 'false'); },
            _supCtrl, () => _set('org.ledger_msg_supplier_text', _supCtrl.text.trim())),
        ],
      ]),
    );
  }
}


/// Dashboard privacy: master admin sets a password that non-master users must
/// enter before dashboard numbers are shown. Deliberately SUBTLE — one quiet
/// row, no big buttons.
class _DashboardPasswordPanel extends StatefulWidget {
  final String orgId;
  const _DashboardPasswordPanel({required this.orgId});
  @override
  State<_DashboardPasswordPanel> createState() => _DashboardPasswordPanelState();
}

class _DashboardPasswordPanelState extends State<_DashboardPasswordPanel> {
  bool _isSet = false;
  bool _loaded = false;

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    try {
      final row = await Supabase.instance.client.from('app_config')
          .select('value').eq('org_id', widget.orgId)
          .eq('key', 'org.dashboard_password').maybeSingle();
      if (mounted) setState(() { _isSet = ((row?['value'] as String?) ?? '').isNotEmpty; _loaded = true; });
    } catch (_) { if (mounted) setState(() => _loaded = true); }
  }

  Future<void> _edit() async {
    final p1 = TextEditingController();
    final p2 = TextEditingController();
    String? error;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setS) => AlertDialog(
        title: Text(_isSet ? 'Change dashboard password' : 'Set dashboard password',
            style: const TextStyle(fontSize: 16)),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Admins and other users will need this password to view the dashboard numbers. You (master admin) always see them.',
              style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
          const SizedBox(height: 12),
          TextField(controller: p1, obscureText: true, autofocus: true,
              decoration: const InputDecoration(labelText: 'New password', isDense: true, border: OutlineInputBorder())),
          const SizedBox(height: 10),
          TextField(controller: p2, obscureText: true,
              decoration: InputDecoration(labelText: 'Confirm password', isDense: true,
                  border: const OutlineInputBorder(), errorText: error)),
        ]),
        actions: [
          if (_isSet)
            TextButton(
              onPressed: () => Navigator.pop(ctx, ''),
              child: const Text('Remove protection', style: TextStyle(color: AppTheme.danger, fontSize: 12.5)),
            ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () {
              if (p1.text.length < 4) { setS(() => error = 'At least 4 characters'); return; }
              if (p1.text != p2.text) { setS(() => error = 'Passwords do not match'); return; }
              Navigator.pop(ctx, p1.text);
            },
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary),
            child: const Text('Save'),
          ),
        ],
      )),
    );
    if (result == null) return;
    try {
      if (result.isEmpty) {
        await Supabase.instance.client.from('app_config').delete()
            .eq('org_id', widget.orgId).eq('key', 'org.dashboard_password');
      } else {
        final hash = sha256.convert(utf8.encode(result)).toString();
        await Supabase.instance.client.from('app_config').upsert({
          'org_id': widget.orgId, 'key': 'org.dashboard_password', 'value': hash,
        }, onConflict: 'key,org_id,branch_id');
      }
      if (mounted) {
        setState(() => _isSet = result.isNotEmpty);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(result.isEmpty ? 'Dashboard protection removed' : 'Dashboard password saved'),
            behavior: SnackBarBehavior.floating));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Could not save: ' + e.toString().split('\n').first),
          behavior: SnackBarBehavior.floating));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded) return const SizedBox.shrink();
    return Container(
      constraints: const BoxConstraints(maxWidth: 760),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.border),
      ),
      child: Row(children: [
        Icon(Icons.lock_outline, size: 16, color: AppTheme.textSecondary.withOpacity(0.8)),
        const SizedBox(width: 10),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Dashboard privacy', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
            const SizedBox(height: 2),
            Text(
              _isSet
                  ? 'Protected — non-master users must enter the password to see dashboard numbers.'
                  : 'Optionally require a password before non-master users can see dashboard numbers.',
              style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary),
            ),
          ]),
        ),
        const SizedBox(width: 12),
        TextButton(
          onPressed: _edit,
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            minimumSize: Size.zero, tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: Text(_isSet ? 'Change' : 'Set password',
              style: const TextStyle(fontSize: 12.5, color: AppTheme.primary, fontWeight: FontWeight.w600)),
        ),
      ]),
    );
  }
}


/// Setup / go-live gate. While the org's migration_complete is false, selling
/// and production are blocked server-side; this panel explains why and lets a
/// master admin flip the org live once opening stock is loaded. Self-hides when
/// the org is already live or the user isn't an admin.
class _GoLivePanel extends ConsumerStatefulWidget {
  final String orgId;
  const _GoLivePanel({required this.orgId});
  @override
  ConsumerState<_GoLivePanel> createState() => _GoLivePanelState();
}

class _GoLivePanelState extends ConsumerState<_GoLivePanel> {
  bool _loaded = false;
  bool _live = true;
  bool _busy = false;

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) { setState(() => _loaded = true); return; }
    try {
      final row = await Supabase.instance.client.from('inventory_settings')
          .select('migration_complete').eq('org_id', widget.orgId).maybeSingle();
      if (mounted) setState(() { _live = (row?['migration_complete'] as bool?) ?? true; _loaded = true; });
    } catch (_) { if (mounted) setState(() => _loaded = true); }
  }

  Future<void> _goLive() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Go live?'),
        content: const Text(
          'Have you finished loading opening stock — with cost prices — for every product, and checked it against your physical count? Once you go live, staff can start selling and producing.',
          style: TextStyle(fontSize: 13.5, height: 1.5)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Not yet')),
          ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Yes, go live')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await Supabase.instance.client.rpc('set_migration_complete',
          params: {'p_org': widget.orgId, 'p_done': true});
      if (!mounted) return;
      setState(() { _live = true; _busy = false; });
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('You\'re live — selling and production are now enabled.')));
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not update: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final role = ref.watch(currentUserProvider)?.role;
    final isAdmin = role == WebUserRole.masterAdmin ||
        role == WebUserRole.admin || role == WebUserRole.superAdmin;
    if (!_loaded || _live || !isAdmin) return const SizedBox.shrink();
    return Container(
      constraints: const BoxConstraints(maxWidth: 1040),
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF7E6),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFF0C36D)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: const [
          Icon(Icons.rocket_launch_outlined, color: Color(0xFFB4791A)),
          SizedBox(width: 10),
          Expanded(child: Text('Setup mode — selling & production are paused',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: Color(0xFF7A5310)))),
        ]),
        const SizedBox(height: 8),
        const Text(
          'Load every product\'s opening stock — with cost prices — and reconcile it to your physical count first. While in setup mode, sales, POS, delivery and production are blocked so you can\'t sell stock you haven\'t entered yet. When your opening balances are complete, go live to start trading.',
          style: TextStyle(fontSize: 13, height: 1.45, color: Color(0xFF7A5310))),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: ElevatedButton.icon(
            onPressed: _busy ? null : _goLive,
            icon: _busy
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : const Icon(Icons.check_circle_outline, size: 18),
            label: const Text('We\'re live — start transacting'),
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFB4791A), foregroundColor: Colors.white),
          ),
        ),
      ]),
    );
  }
}


/// Entry card: opens Admin Settings → Notifications (admins and master admins).
class _NotificationsEntry extends StatelessWidget {
  final String orgId;
  const _NotificationsEntry({required this.orgId});
  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 1040),
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.border),
      ),
      child: Row(children: [
        Container(
          width: 38, height: 38,
          decoration: BoxDecoration(color: AppTheme.primary.withOpacity(0.1), borderRadius: BorderRadius.circular(10)),
          child: const Icon(Icons.notifications_active_outlined, color: AppTheme.primary),
        ),
        const SizedBox(width: 12),
        const Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Notifications', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
            SizedBox(height: 2),
            Text('Choose who gets push / email alerts for approvals, reviews, supervision, orders and transfers — per user and branch.',
                style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
          ]),
        ),
        const SizedBox(width: 12),
        ElevatedButton.icon(
          icon: const Icon(Icons.tune, size: 16),
          label: const Text('Configure'),
          onPressed: () => Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(
              builder: (_) => NotificationRulesScreen(orgId: orgId))),
        ),
      ]),
    );
  }
}


/// Footer notes printed on HR payroll documents, each with its own on/off:
///   Payslip          → hr.payslip_note_enabled / hr.payslip_note_text
///   Payroll register → hr.payroll_register_note_enabled / hr.payroll_register_note_text
class _PayrollNotesPanel extends StatefulWidget {
  final String orgId;
  const _PayrollNotesPanel({required this.orgId});
  @override
  State<_PayrollNotesPanel> createState() => _PayrollNotesPanelState();
}

class _PayrollNotesPanelState extends State<_PayrollNotesPanel> {
  final _slipCtrl = TextEditingController();
  final _regCtrl = TextEditingController();
  bool _slipOn = false, _regOn = false, _loading = true;

  @override
  void initState() { super.initState(); _load(); }
  @override
  void dispose() { _slipCtrl.dispose(); _regCtrl.dispose(); super.dispose(); }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) { setState(() => _loading = false); return; }
    try {
      final rows = await Supabase.instance.client.from('app_config').select('key, value').eq('org_id', widget.orgId)
          .inFilter('key', ['hr.payslip_note_enabled', 'hr.payslip_note_text', 'hr.payroll_register_note_enabled', 'hr.payroll_register_note_text']);
      final cfg = <String, String>{};
      for (final r in rows as List) { cfg[r['key'] as String] = r['value'] as String? ?? ''; }
      if (!mounted) return;
      setState(() {
        _slipOn = cfg['hr.payslip_note_enabled'] == 'true';
        _regOn = cfg['hr.payroll_register_note_enabled'] == 'true';
        _slipCtrl.text = cfg['hr.payslip_note_text'] ?? '';
        _regCtrl.text = cfg['hr.payroll_register_note_text'] ?? '';
        _loading = false;
      });
    } catch (_) { if (mounted) setState(() => _loading = false); }
  }

  Future<void> _set(String key, String value) async {
    if (widget.orgId.isEmpty) return;
    try {
      await Supabase.instance.client.from('app_config').upsert(
        {'key': key, 'value': value, 'org_id': widget.orgId}, onConflict: 'key,org_id,branch_id');
      adminSettingsChangeTick.value++;
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Save failed: $e')));
    }
  }

  Widget _row(String title, String hint, bool on, ValueChanged<bool> onToggle, TextEditingController ctrl, VoidCallback onSave) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(title, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppTheme.textSecondary))),
          Switch(value: on, onChanged: onToggle),
        ]),
        if (on) ...[
          const SizedBox(height: 4),
          TextField(
            controller: ctrl, maxLines: 3, style: const TextStyle(fontSize: 13),
            decoration: InputDecoration(isDense: true, hintText: hint,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8), border: const OutlineInputBorder()),
            onSubmitted: (_) => onSave(),
            onTapOutside: (_) { FocusManager.instance.primaryFocus?.unfocus(); onSave(); },
          ),
        ],
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: AppTheme.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Payroll footer notes', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        const Text('A note printed at the bottom of every payslip and of the payroll register. Toggle each on and type its note.',
          style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary, height: 1.35)),
        const SizedBox(height: 14),
        if (_loading) const Padding(padding: EdgeInsets.symmetric(vertical: 16), child: Center(child: CircularProgressIndicator()))
        else ...[
          _row('Payslip footer note', 'e.g. Any query about this payslip must be raised within 3 days.', _slipOn,
            (v) { setState(() => _slipOn = v); _set('hr.payslip_note_enabled', v ? 'true' : 'false'); },
            _slipCtrl, () => _set('hr.payslip_note_text', _slipCtrl.text.trim())),
          _row('Payroll register footer note', 'e.g. Salaries are paid by the 7th of the following month.', _regOn,
            (v) { setState(() => _regOn = v); _set('hr.payroll_register_note_enabled', v ? 'true' : 'false'); },
            _regCtrl, () => _set('hr.payroll_register_note_text', _regCtrl.text.trim())),
        ],
      ]),
    );
  }
}


/// Who may approve collections (shown while "Require approval for collections" is ON).
/// A master admin picks them from the organisation's ERP users.
class _CollectionApproversPanel extends StatefulWidget {
  final String orgId;
  const _CollectionApproversPanel({required this.orgId});
  @override
  State<_CollectionApproversPanel> createState() => _CollectionApproversPanelState();
}

class _CollectionApproversPanelState extends State<_CollectionApproversPanel> {
  List<String> _names = [];
  bool _loading = true, _canManage = false;

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) { setState(() => _loading = false); return; }
    try {
      final st = await CollectionApprovalState.load(widget.orgId);
      final r = await Supabase.instance.client.from('collection_approvers').select('user_name').eq('org_id', widget.orgId).order('user_name');
      if (!mounted) return;
      setState(() {
        _names = [for (final x in (r as List)) '${x['user_name'] ?? ''}'];
        _canManage = st.canManage;
        _loading = false;
      });
    } catch (_) { if (mounted) setState(() => _loading = false); }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, border: Border.all(color: const Color(0xFFE2E8F0)), borderRadius: BorderRadius.circular(10)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.fact_check_outlined, size: 18, color: AppTheme.primary),
          const SizedBox(width: 8),
          const Expanded(child: Text('Collection approvers', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800))),
          if (_canManage)
            OutlinedButton.icon(
              icon: const Icon(Icons.manage_accounts_outlined, size: 16),
              label: const Text('Choose approvers…'),
              onPressed: () async {
                final ok = await CollectionApproversDialog.show(context, widget.orgId);
                if (ok == true) _load();
              },
            ),
        ]),
        const SizedBox(height: 8),
        if (_loading)
          const LinearProgressIndicator()
        else if (_names.isEmpty)
          const Text('No approvers yet, so nobody can approve collections. Choose at least one.', style: TextStyle(fontSize: 12.5, color: Color(0xFFB45309)))
        else
          Wrap(spacing: 6, runSpacing: 6, children: [for (final n in _names) Chip(label: Text(n, style: const TextStyle(fontSize: 12)), visualDensity: VisualDensity.compact)]),
        const SizedBox(height: 8),
        Text(
          _canManage
              ? 'Any one approver can approve. Nobody approves their own entry unless they are the only approver.'
              : 'Only a master admin can change the approvers.',
          style: const TextStyle(fontSize: 11.5, color: AppTheme.textSecondary),
        ),
      ]),
    );
  }
}


/// Live map: how often the screen refreshes itself (setting `live_map.refresh_seconds`, 0 = off).
class _LiveMapPanel extends StatefulWidget {
  final String orgId;
  const _LiveMapPanel({required this.orgId});
  @override
  State<_LiveMapPanel> createState() => _LiveMapPanelState();
}

class _LiveMapPanelState extends State<_LiveMapPanel> {
  static const _opts = <int, String>{15: 'Every 15 seconds', 30: 'Every 30 seconds', 60: 'Every minute (default)', 120: 'Every 2 minutes', 300: 'Every 5 minutes', 0: 'Off (refresh button only)'};
  int _sec = 60;
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final r = await Supabase.instance.client.from('app_config').select('value')
          .eq('org_id', widget.orgId).eq('key', 'live_map.refresh_seconds').limit(1);
      final n = int.tryParse((r as List).isEmpty ? '' : '${r.first['value']}');
      if (n != null && _opts.containsKey(n)) _sec = n;
    } catch (_) {}
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _save(int v) async {
    final prev = _sec;
    setState(() { _sec = v; _saving = true; });
    try {
      await Supabase.instance.client.from('app_config').upsert({
        'org_id': widget.orgId, 'key': 'live_map.refresh_seconds', 'value': '$v',
      }, onConflict: 'key,org_id,branch_id');
      // Read it back: if the server did not keep it, say so instead of silently reverting later.
      final back = await Supabase.instance.client.from('app_config').select('value')
          .eq('org_id', widget.orgId).eq('key', 'live_map.refresh_seconds').limit(1);
      if ((back as List).isEmpty || '${back.first['value']}' != '$v') {
        throw StateError('the server did not keep the new value');
      }
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Saved. The Live map picks it up within a minute.'), duration: Duration(seconds: 2)));
    } catch (e) {
      if (mounted) {
        setState(() => _sec = prev);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('Could not save', e))));
      }
    }
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12), border: Border.all(color: AppTheme.border)),
      child: _loading
          ? const Center(child: Padding(padding: EdgeInsets.all(8), child: CircularProgressIndicator(strokeWidth: 2)))
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Live update frequency', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800)),
              const SizedBox(height: 4),
              const Text('How often the Live map reloads positions by itself while it is open on today. Changes in the field also arrive instantly.',
                  style: TextStyle(fontSize: 12, color: AppTheme.textSecondary)),
              const SizedBox(height: 10),
              Row(children: [
                SizedBox(
                  width: 260,
                  child: DropdownButtonFormField<int>(
                    value: _sec,
                    isDense: true,
                    decoration: const InputDecoration(border: OutlineInputBorder(), isDense: true),
                    items: [for (final e in _opts.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                    onChanged: _saving ? null : (v) { if (v != null) _save(v); },
                  ),
                ),
                if (_saving) const Padding(padding: EdgeInsets.only(left: 12), child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))),
              ]),
            ]),
    );
  }
}


/// Which main groups may go out on a Delivery Order without stock
/// ('org.do_no_stock_groups': 'all', or a JSON list of main-group names).
class _DoNoStockGroupsPanel extends StatefulWidget {
  final String orgId;
  const _DoNoStockGroupsPanel({required this.orgId});
  @override
  State<_DoNoStockGroupsPanel> createState() => _DoNoStockGroupsPanelState();
}

class _DoNoStockGroupsPanelState extends State<_DoNoStockGroupsPanel> {
  static const _key = 'org.do_no_stock_groups';
  List<String> _groups = [];
  bool _all = true;
  Set<String> _picked = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    final c = Supabase.instance.client;
    try {
      final tax = await c.from('product_taxonomies').select('name')
          .eq('org_id', widget.orgId).eq('taxonomy_type', 'main_group').order('name');
      final cfgRows = await c.from('app_config').select('value, branch_id')
          .eq('org_id', widget.orgId).eq('key', _key);
      Map? cfg;
      for (final r in cfgRows as List) {
        if (r['branch_id'] == null || '${r['branch_id']}'.isEmpty) { cfg = r as Map; break; }
      }
      final raw = '${cfg?['value'] ?? 'all'}'.trim();
      var all = true;
      var picked = <String>{};
      if (raw.startsWith('[')) {
        try {
          picked = (jsonDecode(raw) as List).map((e) => '$e').toSet();
          all = false;
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        _groups = [for (final r in tax as List) '${r['name']}'];
        _all = all;
        _picked = picked;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    final value = _all ? 'all' : jsonEncode(_picked.toList()..sort());
    try {
      await Supabase.instance.client.from('app_config').upsert(
          {'key': _key, 'value': value, 'org_id': widget.orgId}, onConflict: 'key,org_id,branch_id');
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('That did not save: $e')));
        _load();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Padding(padding: EdgeInsets.all(8), child: LinearProgressIndicator());
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('Applies to which main groups?', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 6, children: [
        ChoiceChip(
          label: const Text('All main groups'),
          selected: _all,
          onSelected: (_) { setState(() => _all = true); _save(); },
        ),
        ChoiceChip(
          label: const Text('Only selected'),
          selected: !_all,
          onSelected: (_) { setState(() => _all = false); _save(); },
        ),
      ]),
      if (!_all) ...[
        const SizedBox(height: 10),
        if (_groups.isEmpty)
          const Text('No main groups found.', style: TextStyle(fontSize: 12, color: AppTheme.textSecondary))
        else
          Wrap(spacing: 8, runSpacing: 6, children: [
            for (final g in _groups)
              FilterChip(
                label: Text(g, style: const TextStyle(fontSize: 12)),
                selected: _picked.contains(g),
                onSelected: (v) {
                  setState(() => v ? _picked.add(g) : _picked.remove(g));
                  _save();
                },
              ),
          ]),
        if (_picked.isEmpty && _groups.isNotEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('Nothing ticked yet — every group is still blocked.',
                style: TextStyle(fontSize: 12, color: AppTheme.danger)),
          ),
      ],
    ]);
  }
}


/// The organisation's own voucher code (TTC, UTC …). Set once; then locked.
class _VoucherCodePanel extends StatefulWidget {
  final String orgId;
  const _VoucherCodePanel({required this.orgId});
  @override
  State<_VoucherCodePanel> createState() => _VoucherCodePanelState();
}

class _VoucherCodePanelState extends State<_VoucherCodePanel> {
  final _ctrl = TextEditingController();
  String? _code; // null = not set yet
  bool _loading = true, _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    try {
      final r = await Supabase.instance.client.from('orgs').select('voucher_prefix').eq('id', widget.orgId).maybeSingle();
      final c = '${r?['voucher_prefix'] ?? ''}'.trim();
      if (mounted) setState(() { _code = c.isEmpty ? null : c; _loading = false; });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _set() async {
    final v = _ctrl.text.trim().toUpperCase();
    if (!RegExp(r'^[A-Z]{2,5}$').hasMatch(v)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Use 2 to 5 letters, A to Z only.')));
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Lock this voucher code?'),
        content: Text('New vouchers will read  $v-SI-${DateTime.now().year}-0001.\n\nOnce saved, the code cannot be changed. Vouchers already made keep their numbers.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          ElevatedButton(onPressed: () => Navigator.pop(c, true), child: const Text('Save and lock')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busy = true);
    try {
      await Supabase.instance.client.rpc('set_org_voucher_prefix', params: {'p_org': widget.orgId, 'p_prefix': v});
      VoucherPrefix.forget(widget.orgId);
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e))));
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: _loading
          ? const LinearProgressIndicator()
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Voucher code', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(
                  _code == null
                      ? 'Not set. Vouchers are numbered SI-${DateTime.now().year}-0001. Pick a short code (2 to 5 letters) to put your company in front, like TTC-SI-${DateTime.now().year}-0001.'
                      : 'Locked. New vouchers read $_code-SI-${DateTime.now().year}-0001.',
                  style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
              const SizedBox(height: 10),
              if (_code != null)
                Row(children: [
                  const Icon(Icons.lock_outline, size: 16),
                  const SizedBox(width: 6),
                  Text(_code!, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800, letterSpacing: 1)),
                ])
              else
                Row(children: [
                  SizedBox(
                    width: 140,
                    child: TextField(
                      controller: _ctrl,
                      maxLength: 5,
                      textCapitalization: TextCapitalization.characters,
                      decoration: const InputDecoration(labelText: 'Code', hintText: 'TTC', counterText: '', isDense: true),
                    ),
                  ),
                  const SizedBox(width: 12),
                  ElevatedButton(
                    onPressed: _busy ? null : _set,
                    style: ElevatedButton.styleFrom(backgroundColor: AppTheme.primary, foregroundColor: Colors.white),
                    child: const Text('Save and lock'),
                  ),
                ]),
            ]),
    );
  }
}


/// Branches that may receive goods without a purchase order (GRN without PO).
class _GrnDirectPanel extends StatefulWidget {
  final String orgId;
  const _GrnDirectPanel({required this.orgId});
  @override
  State<_GrnDirectPanel> createState() => _GrnDirectPanelState();
}

class _GrnDirectPanelState extends State<_GrnDirectPanel> {
  static const _key = 'org.grn_direct';
  List<Map<String, dynamic>> _branches = [];
  Set<String> _on = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    try {
      final c = Supabase.instance.client;
      final b = await c.from('branches').select('id,name,is_active').eq('org_id', widget.orgId).order('name');
      final cfg = await c.from('app_config').select('branch_id,value').eq('org_id', widget.orgId).eq('key', _key);
      if (!mounted) return;
      setState(() {
        _branches = [for (final r in b as List) if (r['is_active'] != false) Map<String, dynamic>.from(r as Map)];
        _on = {for (final r in cfg as List) if (r['value'] == 'true' && r['branch_id'] != null) '${r['branch_id']}'};
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _set(String branchId, bool on) async {
    setState(() => on ? _on.add(branchId) : _on.remove(branchId));
    try {
      await Supabase.instance.client.from('app_config').upsert(
          {'key': _key, 'value': on ? 'true' : 'false', 'org_id': widget.orgId, 'branch_id': branchId},
          onConflict: 'key,org_id,branch_id');
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e))));
      _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: _loading
          ? const LinearProgressIndicator()
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Receive goods without a PO', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              const Text('Branches ticked here can start a GRN without a purchase order (pick the supplier, add the products received). From the GRN onwards everything works as usual.',
                  style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
              const SizedBox(height: 6),
              if (_branches.isEmpty) const Text('No branches.', style: TextStyle(fontSize: 12.5)),
              for (final b in _branches)
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  activeColor: AppTheme.primary,
                  title: Text('${b['name'] ?? b['id']}'),
                  value: _on.contains('${b['id']}'),
                  onChanged: (v) => _set('${b['id']}', v),
                ),
            ]),
    );
  }
}


/// Delivery Order print: optional columns, chosen per branch (app_config 'org.do_print_cols',
/// value = comma list of 'size' and/or 'qty'). Nothing ticked = the usual print.
class _DoPrintColsPanel extends StatefulWidget {
  final String orgId;
  final String cfgKey; // 'org.do_print_cols', 'org.so_print_cols' or 'org.si_print_cols'
  final String title;
  const _DoPrintColsPanel({required this.orgId, this.cfgKey = 'org.do_print_cols', this.title = 'Delivery Order print: extra columns'});
  bool get isDo => cfgKey == 'org.do_print_cols';
  @override
  State<_DoPrintColsPanel> createState() => _DoPrintColsPanelState();
}

class _DoPrintColsPanelState extends State<_DoPrintColsPanel> {
  String get _key => widget.cfgKey;
  List<Map<String, dynamic>> _branches = [];
  final Map<String, Set<String>> _cols = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.orgId.isEmpty) {
      setState(() => _loading = false);
      return;
    }
    try {
      final c = Supabase.instance.client;
      final b = await c.from('branches').select('id,name,is_active').eq('org_id', widget.orgId).order('name');
      final cfg = await c.from('app_config').select('branch_id,value').eq('org_id', widget.orgId).eq('key', _key);
      if (!mounted) return;
      setState(() {
        _branches = [for (final r in b as List) if (r['is_active'] != false) Map<String, dynamic>.from(r as Map)];
        _cols.clear();
        for (final r in cfg as List) {
          if (r['branch_id'] == null) continue;
          _cols['${r['branch_id']}'] = '${r['value'] ?? ''}'.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
        }
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _set(String branchId, String col, bool on) async {
    final cur = Set<String>.from(_cols[branchId] ?? {});
    on ? cur.add(col) : cur.remove(col);
    setState(() => _cols[branchId] = cur);
    try {
      await Supabase.instance.client.from('app_config').upsert(
          {'key': _key, 'value': (cur.toList()..sort()).join(','), 'org_id': widget.orgId, 'branch_id': branchId},
          onConflict: 'key,org_id,branch_id');
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e))));
      _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: _loading
          ? const LinearProgressIndicator()
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(widget.title, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              const Text(
                  'Tick the extra columns each branch wants on the screen and on the printout. Master Pack Size is the pieces per master pack '
                  'from the product profile; Master Pack Qty is the delivered quantity divided by that size. Unticked columns stay off the print.',
                  style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
              const SizedBox(height: 6),
              if (_branches.isEmpty) const Text('No branches.', style: TextStyle(fontSize: 12.5)),
              for (final b in _branches) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text('${b['name'] ?? b['id']}', style: const TextStyle(fontWeight: FontWeight.w600)),
                ),
                Wrap(spacing: 18, children: [
                  for (final c in [
                    if (widget.isDo) ('unit', 'Pack Unit'),
                    ('size', 'Master Pack Size'), ('qty', 'Master Pack Qty'),
                  ])
                    Row(mainAxisSize: MainAxisSize.min, children: [
                      Checkbox(
                        value: (_cols['${b['id']}'] ?? {}).contains(c.$1),
                        onChanged: (v) => _set('${b['id']}', c.$1, v == true),
                      ),
                      Text(c.$2),
                    ]),
                ]),
              ],
            ]),
    );
  }
}


/// Remark templates: ready-made remarks offered in the Remarks box of Sales Orders, Delivery Orders
/// and Sales Invoices.
class _RemarkTemplatesPanel extends StatefulWidget {
  final String orgId;
  const _RemarkTemplatesPanel({required this.orgId});
  @override
  State<_RemarkTemplatesPanel> createState() => _RemarkTemplatesPanelState();
}

class _RemarkTemplatesPanelState extends State<_RemarkTemplatesPanel> {
  List<String> _list = [];
  bool _loading = true;
  final _ctrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    RemarkTemplates.load(widget.orgId).then((t) { if (mounted) setState(() { _list = t; _loading = false; }); });
  }

  @override
  void dispose() { _ctrl.dispose(); super.dispose(); }

  Future<void> _set(List<String> next) async {
    final old = _list;
    setState(() => _list = next);
    try {
      await RemarkTemplates.save(widget.orgId, next);
    } catch (e) {
      if (mounted) {
        setState(() => _list = old);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(friendlyError('That did not save', e))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10), border: Border.all(color: AppTheme.border)),
      child: _loading
          ? const LinearProgressIndicator()
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Remark templates', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              const Text('Ready-made remarks. They appear under the bookmark icon in the Remarks box of Sales Orders, Delivery Orders and Invoices.',
                  style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary)),
              const SizedBox(height: 8),
              for (var i = 0; i < _list.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(children: [
                    Expanded(child: Text(_list[i], style: const TextStyle(fontSize: 13))),
                    IconButton(
                      tooltip: 'Remove',
                      icon: const Icon(Icons.close, size: 16),
                      onPressed: () => _set([..._list]..removeAt(i)),
                    ),
                  ]),
                ),
              Row(children: [
                Expanded(child: TextField(
                  controller: _ctrl,
                  decoration: const InputDecoration(isDense: true, border: OutlineInputBorder(), hintText: 'New template, e.g. Goods once sold will not be returned'),
                  onSubmitted: (_) => _add(),
                )),
                const SizedBox(width: 8),
                ElevatedButton(onPressed: _add, child: const Text('Add')),
              ]),
            ]),
    );
  }

  void _add() {
    final t = _ctrl.text.trim();
    if (t.isEmpty || _list.contains(t)) return;
    _ctrl.clear();
    _set([..._list, t]);
  }
}
