import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../database/database.dart';
import '../services/app_events.dart';
import '../models/models.dart';
import '../services/outlet_service.dart';
import '../services/print_options_service.dart';
import '../services/print_queue_service.dart';
import '../services/printer_service.dart';
import '../services/receipt_builder.dart';
import '../utils/charge_math.dart';
import '../utils/ulid.dart';
import 'sync_queue_repository.dart';

class OrderRepository {
  final AppDatabase _db = AppDatabase.instance;
  final SyncQueueRepository _sync = SyncQueueRepository();
  final PrinterService _printer = PrinterService();

  static String _snapshotMenuKind(String? kind) =>
      const ['food', 'beverage', 'activity', 'other'].contains(kind)
          ? kind!
          : 'other';

  // ==================== CREATE ORDER ====================

  Future<Order> createOrder({
    required String tableNumber,
    String? customerName,
    String? customerPhone,
    String? customerId,
    int pax = 1,
    required List<OrderItemInput> items,
    String? waiterName,
    String? createdBy,
    String? reservationId,
  }) async {
    final db = await _db.database;
    final now = DateTime.now();
    final orderId = Ulid.generate();

    // Calculate total from items
    double totalAmount = 0;
    final orderItems = <OrderItem>[];

    for (final input in items) {
      final product = await _getProduct(input.productId);
      if (product == null) throw Exception('Produk tidak ditemukan');

      final item = OrderItem(
        id: Ulid.generate(),
        orderId: orderId,
        productId: product.id,
        productName: product.name,
        categoryId: product.categoryId,
        menuKind: _snapshotMenuKind(product.menuKind),
        qty: input.qty,
        price: product.price + SelectedAddon.totalOf(input.addons),
        destination: await _determineDestination(product),
        itemStatus: 'pending',
        notes: input.notes ?? '',
        addons: _encodeAddons(input.addons),
        waiterName: waiterName ?? '',
        isAdditional: 0,
        createdAt: now,
        updatedAt: now,
      );
      orderItems.add(item);
      totalAmount += item.subtotal;
    }

    // Create order
    final order = Order(
      id: orderId,
      tableNumber: tableNumber,
      customerName: customerName,
      customerPhone: customerPhone,
      customerId: customerId,
      pax: pax,
      basketSize: orderItems.length,
      totalAmount: totalAmount,
      paidAmount: 0,
      orderStatus: 'cooking',
      createdBy: createdBy,
      paymentStatus: 'unpaid',
      reservationId: reservationId,
      createdAt: now,
      updatedAt: now,
    );

    await db.transaction((txn) async {
      await txn.insert('orders', order.toMap());
      for (final item in orderItems) {
        await txn.insert('order_items', item.toMap());
      }
      // Update table status to occupied
      await txn.update(
        'tables',
        {'status': 'occupied', 'updated_at': now.toIso8601String()},
        where: 'table_number = ?',
        whereArgs: [tableNumber],
      );
    });

    // Apply auto charges
    await _applyAutoCharges(orderId);

    // Sync order (belum bayar) ke cloud
    await _enqueueOrder(orderId, 'create');

    // Enqueue tiket dapur/bar (durable + retry). Tidak memblokir return.
    await enqueueKitchenPrints(
      order: order,
      items: orderItems,
      isAdditional: false,
      waiterName: waiterName ?? '',
    );

    notifyDataChanged('order_created');
    return order;
  }

  // ==================== GET ORDER ====================

  Future<Order?> getOrderById(String id) async {
    final results = await _db.query('orders', where: 'id = ?', whereArgs: [id]);
    if (results.isEmpty) return null;
    return Order.fromMap(results.first);
  }

  /// Daftar order yang sudah di-void (untuk Histori Void), terbaru dulu.
  Future<List<Order>> getVoidedOrders({int limit = 100}) async {
    final results = await _db.query(
      'orders',
      where: 'voided_at IS NOT NULL',
      orderBy: 'voided_at DESC',
      limit: limit,
    );
    return results.map((m) => Order.fromMap(m)).toList();
  }

  /// Transaksi yang sudah dibayar & belum di-void (untuk dipilih saat void).
  Future<List<Order>> getRecentPaidOrders({int limit = 50}) async {
    final results = await _db.query(
      'orders',
      where: "payment_status = 'paid' AND voided_at IS NULL AND is_holding = 0",
      orderBy: 'updated_at DESC',
      limit: limit,
    );
    return results.map((m) => Order.fromMap(m)).toList();
  }

  /// Void (batalkan) transaksi yang SUDAH dibayar. Menandai order void,
  /// membatalkan transaksi terkait, dan mengembalikan pembayaran (paid_amount=0,
  /// status unpaid) agar tidak terhitung di pendapatan.
  Future<void> voidPaidOrder({
    required String orderId,
    required String voidedBy,
    required String reason,
  }) async {
    final order = await getOrderById(orderId);
    if (order == null) throw Exception('Order tidak ditemukan');
    if (order.isHolding == 1) throw Exception(_holdingOrderDeniedMsg);
    if (order.isVoided) throw Exception('Order sudah di-void');
    if (!order.isPaid) {
      throw Exception('Hanya transaksi yang sudah dibayar yang bisa di-void');
    }

    final db = await _db.database;
    final now = DateTime.now();
    final refundMovementId = Ulid.generate();
    final voidedItems = await getOrderItems(orderId);
    final payRows = await db.rawQuery(
      'SELECT payment_method, COALESCE(SUM(amount), 0) AS total FROM payments WHERE order_id = ? GROUP BY payment_method',
      [orderId],
    );
    final paymentBreakdown = <String, double>{};
    for (final r in payRows) {
      final m = (r['payment_method'] as String?) ?? '';
      final t = (r['total'] as num?)?.toDouble() ?? 0;
      if (m.isNotEmpty && t > 0) paymentBreakdown[m] = t;
    }

    // Refund tunai yang berasal dari SHIFT SEBELUMNYA (sudah ditutup & sudah
    // melapor ke cloud): kas fisiknya sudah menjadi bagian dari carry-over /
    // modal shift yang sedang berjalan. Bila tidak dikoreksi, kas seharusnya
    // shift berjalan tidak berkurang walau uang tunai fisik keluar dari laci
    // saat refund — kasir yang bertugas sekarang tampak "kurang setor".
    // Refund atas pembayaran DALAM shift yang sama TIDAK perlu dicatat di
    // sini: exclusion `o.voided_at IS NULL` pada perhitungan penjualan shift
    // itu sendiri sudah otomatis mengeluarkan pembayarannya dari kas tunai
    // (self-healing) — mencatatnya lagi di sini akan mengurangi dua kali.
    final activeShift = await _getActiveShift();
    double crossShiftCashRefund = 0;
    if (activeShift != null) {
      final cashRows = await db.rawQuery(
        '''
        SELECT COALESCE(SUM(amount), 0) AS total FROM payments
        WHERE order_id = ? AND payment_method = 'cash' AND created_at < ?
        ''',
        [orderId, activeShift.openedAt.toLocal().toIso8601String()],
      );
      crossShiftCashRefund = (cashRows.first['total'] as num?)?.toDouble() ?? 0;
    }

    await db.transaction((txn) async {
      // Tandai order void + kembalikan pembayaran
      await txn.update(
        'orders',
        {
          'voided_at': now.toIso8601String(),
          'voided_by': voidedBy,
          'void_reason': reason,
          'paid_amount': 0,
          'payment_status': 'unpaid',
          'updated_at': now.toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [orderId],
      );
      // Batalkan transaksi terkait
      await txn.update(
        'transactions',
        {
          'status': 'cancelled',
          'cancelled_at': now.toIso8601String(),
          'cancelled_by': voidedBy,
          'cancel_reason': reason,
          'updated_at': now.toIso8601String(),
        },
        where: "order_id = ? AND status != 'cancelled'",
        whereArgs: [orderId],
      );
      if (activeShift != null && crossShiftCashRefund > 0) {
        await txn.insert('cashier_cash_movements', {
          'id': refundMovementId,
          'shift_id': activeShift.id,
          'movement_type': 'out',
          'amount': crossShiftCashRefund,
          'counterpart_name': 'Refund void (shift sebelumnya)',
          'note':
              'Void order #${orderId.substring(0, 8).toUpperCase()} — dibayar tunai sebelum shift ini dibuka',
          'created_at': now.toIso8601String(),
        });
      }
    });

    if (activeShift != null && crossShiftCashRefund > 0) {
      await _sync.enqueue(
        entityType: 'cashier_cash_movement',
        entityId: refundMovementId,
        operation: 'create',
        payload: {
          'local_id': refundMovementId,
          'shift_id': activeShift.id,
          'movement_type': 'out',
          'amount': crossShiftCashRefund,
          'counterpart_name': 'Refund void (shift sebelumnya)',
          'note':
              'Void order #${orderId.substring(0, 8).toUpperCase()} — dibayar tunai sebelum shift ini dibuka',
          'created_at': _isoUtc(now),
        },
      );
    }

    // Sync status order (kini void) ke cloud
    await _enqueueOrder(orderId, 'upsert');
    notifyDataChanged('order_updated');

    // Cetak bukti VOID TRANSAKSI ke printer kasir (durable queue).
    await _enqueueVoidOrderPrint(
      order: order,
      items: voidedItems,
      paymentBreakdown: paymentBreakdown,
      voidedBy: voidedBy,
      reason: reason,
      voidedAt: now,
      crossShiftCashRefund: crossShiftCashRefund,
    );
  }

  /// Order reservasi yang belum dibatalkan, termasuk yang sudah lunas.
  /// Daftar cloud bisa tertinggal saat offline; order lunas tetap mencegah
  /// reservasi yang sama dibuka dan ditagih kembali.
  Future<Order?> getOrderByReservation(String reservationId) async {
    final db = await _db.database;
    final rows = await db.query(
      'orders',
      where: 'reservation_id = ? AND voided_at IS NULL',
      whereArgs: [reservationId],
      orderBy:
          "CASE WHEN payment_status = 'paid' THEN 0 ELSE 1 END, created_at DESC",
      limit: 1,
    );
    return rows.isEmpty ? null : Order.fromMap(rows.first);
  }

  Future<Order?> getOrderByTable(String tableNumber) async {
    final results = await _db.query(
      'orders',
      where:
          "table_number = ? AND payment_status != 'paid' AND voided_at IS NULL AND is_holding = 0",
      whereArgs: [tableNumber],
      orderBy: 'created_at DESC',
      limit: 1,
    );
    if (results.isEmpty) return null;
    return Order.fromMap(results.first);
  }

  /// Order aktif (belum lunas, tidak void) terbaru per meja dalam SATU query.
  /// Hindari N+1 saat memuat daftar meja (waiter/kasir).
  Future<Map<String, Order>> getActiveOrdersByTable() async {
    final results = await _db.query(
      'orders',
      where:
          "payment_status != 'paid' AND voided_at IS NULL AND is_holding = 0",
      orderBy: 'created_at DESC',
    );
    final map = <String, Order>{};
    for (final r in results) {
      final o = Order.fromMap(r);
      map.putIfAbsent(o.tableNumber, () => o); // pertama = terbaru per meja
    }
    return map;
  }

  // ==================== ORDER ITEMS ====================

  Future<List<OrderItem>> getOrderItems(String orderId) async {
    final results = await _db.query(
      'order_items',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'created_at ASC',
    );
    return results.map((m) => OrderItem.fromMap(m)).toList();
  }

  Future<void> addItemToOrder({
    required String orderId,
    required List<OrderItemInput> items,
    String waiterName = '',
  }) async {
    final db = await _db.database;
    final now = DateTime.now();

    final order = await getOrderById(orderId);
    if (order == null) throw Exception('Order tidak ditemukan');
    if (order.isHolding == 1) throw Exception(_holdingOrderDeniedMsg);
    if (order.isPaid) throw Exception('Order sudah dibayar');
    if (order.isVoided) throw Exception('Order sudah di-void');

    // Fetch products before transaction to avoid locking _db inside txn
    final orderItems = <OrderItem>[];
    for (final input in items) {
      final product = await _getProduct(input.productId);
      if (product == null) throw Exception('Produk tidak ditemukan');
      orderItems.add(OrderItem(
        id: Ulid.generate(),
        orderId: orderId,
        productId: product.id,
        productName: product.name,
        categoryId: product.categoryId,
        menuKind: _snapshotMenuKind(product.menuKind),
        qty: input.qty,
        price: product.price + SelectedAddon.totalOf(input.addons),
        destination: await _determineDestination(product),
        itemStatus: 'pending',
        notes: input.notes ?? '',
        addons: _encodeAddons(input.addons),
        waiterName: waiterName,
        isAdditional: 1,
        createdAt: now,
        updatedAt: now,
      ));
    }

    await db.transaction((txn) async {
      for (final item in orderItems) {
        await txn.insert('order_items', item.toMap());
      }
    });

    // Pajak/charge otomatis ikut subtotal baru + recalc total & basket_size.
    await _reapplyAutoChargesAndRecalc(orderId);

    // Sync perubahan order (item tambahan) ke cloud
    await _enqueueOrder(orderId, 'upsert');

    // Enqueue tiket tambahan ke dapur/bar
    await enqueueKitchenPrints(
      order: order,
      items: orderItems,
      isAdditional: true,
      waiterName: waiterName,
    );

    notifyDataChanged('order_items_added');
  }

  /// Recover orders whose latest durable outbox revision is missing or stale.
  /// A successful older revision cannot cover a newer offline payment/edit.
  Future<int> enqueueUnsyncedActiveOrders() async {
    final db = await _db.database;
    final rows = await db.query('orders',
        columns: ['id'],
        where: "payment_status != 'paid' AND voided_at IS NULL");
    var enqueued = 0;
    for (final row in rows) {
      if (await _enqueueOrder(row['id'] as String, 'upsert',
          onlyIfStale: true)) {
        enqueued++;
      }
    }
    return enqueued;
  }

  /// Backfill PENYELAMAT untuk pembayaran LUNAS yang kehilangan entri outbox:
  /// transaksi ter-commit tetapi tidak punya baris sync_queue sama sekali
  /// (mis. app tertutup/crash tepat setelah commit pembayaran, sebelum outbox
  /// tertulis — enqueue berada di luar txn DB — atau enqueue error yang
  /// tertelan catch). Tanpa ini pembayaran tsb TIDAK AKAN PERNAH sampai ke
  /// cloud: enqueueUnsyncedActiveOrders sengaja melewati order 'paid', dan
  /// retryFailed() hanya menyentuh baris antrian yang sudah ada.
  ///
  /// Jendela [days] membatasi pemindaian agar riwayat lama yang entri
  /// sukses-nya sudah dipurge retensi (>= 90 hari) tidak dianggap 'hilang'.
  /// Kiriman ulang pun aman: cloud meng-upsert idempoten per local_id.
  /// Payload dibangun ulang dari tabel transactions/payments; nominal uang
  /// diambil dari baris payments (kembalian tidak tercatat → change 0).
  Future<int> enqueueUnsyncedPaidTransactions({int days = 7}) async {
    final db = await _db.database;
    final cutoff =
        DateTime.now().subtract(Duration(days: days)).toIso8601String();
    final rows = await db.rawQuery(
      '''
      SELECT t.* FROM transactions t
      WHERE t.cancelled_at IS NULL AND t.transaction_date >= ?
        AND NOT EXISTS (SELECT 1 FROM sync_queue q
                        WHERE q.entity_type = 'transaction' AND q.entity_id = t.id)
    ''',
      [cutoff],
    );
    var enqueued = 0;
    for (final row in rows) {
      final tx = Transaction.fromMap(row);
      final order = await getOrderById(tx.orderId);
      if (order == null) continue; // order sudah dipurge — tak bisa dibangun
      final items = await getOrderItems(order.id);
      final payRows = await db.query(
        'payments',
        where: 'order_id = ?',
        whereArgs: [order.id],
        orderBy: 'created_at ASC',
      );
      final paymentsList = payRows
          .map((r) => {
                'payment_method': r['payment_method'],
                'amount': (r['amount'] as num).toDouble(),
                'payment_note': r['payment_note'],
                'created_at': _isoUtcStr(r['created_at'] as String),
              })
          .toList();
      final paidSum =
          paymentsList.fold<double>(0, (s, p) => s + (p['amount'] as double));
      await _enqueueTransaction(
        transaction: tx,
        order: order,
        items: items,
        paymentMethod: tx.paymentMethod,
        paidAmount: paymentsList.isEmpty ? order.totalAmount : paidSum,
        changeAmount: 0,
        cashierId: tx.createdBy ?? '',
        payments: paymentsList.isEmpty ? null : paymentsList,
      );
      // Status order (paid) ikut disusulkan agar cloud tidak menampilkan
      // order ini sebagai belum lunas.
      await _enqueueOrder(order.id, 'upsert');
      enqueued++;
    }
    return enqueued;
  }

  /// Rincian add-on disimpan sebagai JSON di `order_items.addons`. Nama dan
  /// harga ikut dibekukan di baris pesanan supaya struk lama tidak ikut berubah
  /// ketika master add-on diedit atau dihapus. String kosong untuk baris tanpa
  /// add-on — bukan '[]' — agar baris lama & baru terbaca seragam.
  String _encodeAddons(List<SelectedAddon> addons) =>
      addons.isEmpty ? '' : jsonEncode(addons.map((a) => a.toJson()).toList());

  /// Timestamp untuk payload cloud: SELALU UTC + 'Z' (zona eksplisit) agar
  /// server tidak salah menafsir waktu lokal sebagai UTC. Penyimpanan DB lokal
  /// tetap pakai waktu lokal (query "hari ini"/laporan berbasis lokal).
  String _isoUtc(DateTime dt) => dt.toUtc().toIso8601String();

  /// Versi untuk string waktu lokal dari DB (tanpa zona) → ISO 8601 UTC.
  String _isoUtcStr(String s) => DateTime.parse(s).toUtc().toIso8601String();

  /// Label "Pemesan" sama persis dengan struk (lihat _orderersLabel di
  /// CashierController): gabungan nama pemesan unik dari item (dipisah koma),
  /// fallback ke pembuat order bila item tak ber-nama.
  String _orderersLabel(List<OrderItem> items, Order order) {
    final names = <String>{};
    for (final it in items) {
      final n = it.waiterName.trim();
      if (n.isNotEmpty) names.add(n);
    }
    if (names.isEmpty) return order.createdBy ?? '';
    return names.join(', ');
  }

  /// Masukkan order (termasuk yang belum dibayar) ke antrian sync cloud.
  /// Meniru enqueueOrderSync di app-pos: kirim status & item terkini setiap
  /// kali order berubah (create / tambah item / dll).
  Future<bool> _enqueueOrder(String orderId, String operation,
      {bool onlyIfStale = false}) async {
    try {
      // Capture one consistent SQLite view: payment totals and their rows must
      // describe the same revision when used to recover another device.
      final db = await _db.database;
      return await db.transaction((txn) async {
        final rows =
            await txn.query('orders', where: 'id = ?', whereArgs: [orderId]);
        if (rows.isEmpty) return false;
        final order = Order.fromMap(rows.single);
        if (onlyIfStale) {
          // Recheck inside the same transaction as capture + replacement.
          // Concurrent backfills cannot replace a newer pending snapshot.
          if (order.isPaid || order.isVoided) return false;
          final queued = await txn.query('sync_queue',
              columns: ['status', 'payload'],
              where: "entity_type = 'order' AND entity_id = ?",
              whereArgs: [orderId],
              orderBy: 'id DESC',
              limit: 1);
          if (queued.isNotEmpty &&
              ['pending', 'success'].contains(queued.single['status'])) {
            try {
              final payload = jsonDecode(queued.single['payload'] as String);
              if (payload is Map && payload['payment_info'] is Map) {
                final restore = payload['payment_info']['restore'];
                final revision = DateTime.tryParse('${payload['updated_at']}');
                if (restore is Map &&
                    restore['version'] == 1 &&
                    restore['payments'] is List &&
                    restore['charges'] is List &&
                    revision != null &&
                    revision.isAtSameMomentAs(order.updatedAt)) {
                  return false;
                }
              }
            } catch (_) {
              // Malformed historical outbox rows must not suppress recovery.
            }
          }
        }
        final itemRows = await txn
            .query('order_items', where: 'order_id = ?', whereArgs: [orderId]);
        final payments = await txn.query('payments',
            where: 'order_id = ?',
            whereArgs: [orderId],
            orderBy: 'created_at ASC, id ASC');
        final chargeRows = await txn.rawQuery(
            'SELECT c.*, m.id AS master_id, m.sync_id AS master_sync_id '
            'FROM order_additional_charges c '
            'LEFT JOIN additional_charges m ON m.id = c.charge_id '
            'WHERE c.order_id = ?',
            [orderId]);
        final portableCharges = <Map<String, dynamic>>[];
        for (final charge in chargeRows) {
          String? syncId = charge['master_sync_id'] as String?;
          if (charge['charge_id'] != null) {
            if (charge['master_id'] == null) {
              throw StateError('Master biaya order tidak ditemukan');
            }
            if (syncId == null || syncId.isEmpty) {
              syncId = Ulid.generate();
              await txn.update('additional_charges', {'sync_id': syncId},
                  where: 'id = ?', whereArgs: [charge['charge_id']]);
            }
          }
          portableCharges.add({
            'sync_id': syncId,
            'is_auto': charge['charge_id'] != null,
            for (final key in [
              'name',
              'charge_type',
              'value',
              'applied_amount'
            ])
              key: charge[key],
            'created_at': _isoUtcStr(charge['created_at'] as String),
            'updated_at': _isoUtcStr(charge['updated_at'] as String),
          });
        }
        final items = itemRows.map(OrderItem.fromMap).toList();
        final charges = chargeRows.map(OrderAdditionalCharge.fromMap).toList();

        // Diskon bill = total charge diskon manual (name 'Diskon', applied negatif).
        // Kompliment TIDAK dihitung sebagai diskon — dikirim via is_complimentary.
        final billDiscount = charges
            .where(
                (c) => c.isManual && c.name == 'Diskon' && c.appliedAmount < 0)
            .fold<double>(0, (s, c) => s + c.appliedAmount.abs());

        // Kompliment seluruh order → setiap item ditandai gratis (cloud menghitung
        // nilai kompliment dari subtotal item ber-is_complimentary).
        final isCompliment = order.complimentedAt != null;

        final payload = {
          'local_id': order.id,
          'table_number': order.tableNumber,
          'customer_name': order.customerName ?? '',
          'customer_phone':
              order.customerPhone ?? '', // no HP customer (opsional)
          'created_by': order.createdBy ?? '', // pembuat order (1 orang)
          'orderer_name': _orderersLabel(items, order), // label pemesan = struk
          'pax': order.pax,
          'total_amount': order.totalAmount,
          'status': order.orderStatus,
          if (order.isHolding == 1) 'is_holding': true, // order Meja Titipan
          'items': items
              .map((it) => {
                    'id': it.id,
                    if (it.productId != null) 'product_id': it.productId,
                    'product_name': it.productName,
                    'menu_kind': it.menuKind,
                    'qty': it.qty,
                    'price': it.price,
                    'subtotal': it.subtotal,
                    'destination': it.destination,
                    'status': it.itemStatus,
                    'waiter_name': it.waiterName, // pemesan item ini
                    'category_id': it.categoryId,
                    'notes': it.notes,
                    'addons': it.addons,
                    'is_additional': it.isAdditional,
                    'created_at': _isoUtc(it.createdAt),
                    'updated_at': _isoUtc(it.updatedAt),
                    if (isCompliment) 'is_complimentary': true,
                  })
              .toList(),
          'payment_info': {
            'paid_amount': order.paidAmount,
            'payment_status': order.paymentStatus,
            'restore': {
              'version': 1,
              'payments': payments
                  .map((payment) => {
                        for (final key in [
                          'id',
                          'amount',
                          'payment_method',
                          'payment_note',
                          'created_by'
                        ])
                          key: payment[key],
                        'created_at':
                            _isoUtcStr(payment['created_at'] as String),
                      })
                  .toList(),
              'charges': portableCharges,
              'reservation_id': order.reservationId,
              'created_by': order.createdBy,
              'customer_phone': order.customerPhone,
              'customer_id': order.customerId,
              'is_holding': order.isHolding,
              'is_merged': order.isMerged,
              'merged_from': order.mergedFrom,
              'discount_note': order.discountNote,
            },
            if (billDiscount > 0) 'discount': billDiscount,
            if (billDiscount > 0 &&
                order.discountNote != null &&
                order.discountNote!.isNotEmpty)
              'discount_note': order.discountNote,
            if (order.voidedAt != null) ...{
              'voided_at': _isoUtc(order.voidedAt!),
              'voided_by': order.voidedBy ?? '', // siapa yang void
              'void_reason': order.voidReason ?? '', // alasan void
            },
            if (order.complimentedAt != null) ...{
              'complimented_at': _isoUtc(order.complimentedAt!),
              'compliment_by': order.complimentBy ?? '',
              'compliment_reason': order.complimentReason ?? '',
            },
          },
          'version': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'created_at': _isoUtc(order.createdAt),
          'updated_at': _isoUtc(order.updatedAt),
        };

        await _sync.enqueue(
          entityType: 'order',
          entityId: order.id,
          operation: operation,
          payload: payload,
          executor: txn,
        );
        return true;
      });
    } catch (e) {
      debugPrint('enqueueOrder error: $e');
      return false;
    }
  }

  // ==================== UPDATE ITEM STATUS ====================

  Future<void> updateItemStatus(String itemId, String status) async {
    final now = DateTime.now().toIso8601String();
    final db = await _db.database;
    final orderId = await db.transaction((txn) async {
      final rows = await txn.query('order_items',
          columns: ['order_id'], where: 'id = ?', whereArgs: [itemId]);
      if (rows.isEmpty) return null;
      final id = rows.single['order_id'] as String;
      await txn.update(
          'order_items', {'item_status': status, 'updated_at': now},
          where: 'id = ?', whereArgs: [itemId]);
      final items = await txn.query('order_items',
          columns: ['item_status'], where: 'order_id = ?', whereArgs: [id]);
      final allServed = items.every((item) => item['item_status'] == 'served');
      final allReady = items.every((item) =>
          item['item_status'] == 'ready' || item['item_status'] == 'served');
      // Every line edit advances its parent revision, even when other lines
      // keep the overall kitchen status unchanged. Backfill can then recover
      // a crash before the snapshot enqueue below.
      await txn.update(
          'orders',
          {
            'updated_at': now,
            if (allServed)
              'order_status': 'served'
            else if (allReady)
              'order_status': 'ready',
          },
          where: 'id = ?',
          whereArgs: [id]);
      return id;
    });
    if (orderId != null) await _enqueueOrder(orderId, 'upsert');
    notifyDataChanged('order_updated');
  }

  /// VOID (hapus) satu item dari order yang belum lunas. Otorisasi manager/SVP
  /// dicek di controller. Item dihapus lokal + total dihitung ulang; event
  /// void item dikirim ke cloud untuk audit (siapa & alasan).
  /// Void item. [qty] null / ≥ qty baris → void SELURUH baris (dihapus);
  /// [qty] lebih kecil → void SEBAGIAN (qty baris dikurangi). Audit mencatat
  /// jumlah unit yang di-void.
  Future<void> voidOrderItem({
    required String itemId,
    required String voidedBy,
    String reason = '',
    int? qty,
  }) async {
    final db = await _db.database;
    late final String orderId;
    late final Order voidedOrder;
    late final OrderItem voidedItem;
    late final int voidedQty;
    final now = DateTime.now();

    // Mutasi item + log lokal order_item_voids + antrean outbox audit berjalan
    // dalam SATU transaksi atomik — tidak mungkin item hilang tanpa jejak.
    await db.transaction((txn) async {
      final itemRows =
          await txn.query('order_items', where: 'id = ?', whereArgs: [itemId]);
      if (itemRows.isEmpty) throw Exception('Item tidak ditemukan');
      final item = OrderItem.fromMap(itemRows.first);
      orderId = item.orderId;

      final orderRows =
          await txn.query('orders', where: 'id = ?', whereArgs: [orderId]);
      if (orderRows.isEmpty) throw Exception('Order tidak ditemukan');
      final order = Order.fromMap(orderRows.first);
      if (order.isPaid) throw Exception('Order sudah dibayar');
      if (order.isVoided) throw Exception('Order sudah dibatalkan');
      if (order.paidAmount > 0) {
        throw Exception(
            'Order sudah ada pembayaran sebagian, tidak bisa hapus item');
      }

      final n = (qty == null || qty >= item.qty || qty < 1) ? item.qty : qty;
      voidedOrder = order;
      voidedItem = item;
      voidedQty = n;
      final eventId = Ulid.generate();

      await txn.insert('order_item_voids', {
        'id': eventId,
        'item_id': item.id,
        'order_id': order.id,
        'table_number': order.tableNumber,
        'is_holding': order.isHolding,
        'product_name': item.productName,
        'qty': n,
        'price': item.price,
        'subtotal': item.price * n,
        'voided_by': voidedBy,
        'void_reason': reason,
        'voided_at': now.toIso8601String(),
      });

      if (n >= item.qty) {
        await txn.delete('order_items', where: 'id = ?', whereArgs: [itemId]);
      } else {
        await txn.update(
          'order_items',
          {'qty': item.qty - n, 'updated_at': now.toIso8601String()},
          where: 'id = ?',
          whereArgs: [itemId],
        );
      }

      await _enqueueOrderItemVoid(
        order,
        item,
        voidedBy,
        reason,
        now,
        voidQty: n,
        eventId: eventId,
        executor: txn,
      );
    });

    // Subtotal berubah → pajak & total dihitung ulang.
    await _reapplyAutoChargesAndRecalc(orderId);
    // Kirim status order terbaru (item & total) ke cloud.
    await _enqueueOrder(orderId, 'upsert');
    notifyDataChanged('order_updated');

    // Cetak bukti VOID ITEM / VOID TITIPAN ke printer kasir (+ dapur/bar bila opsi aktif).
    await _enqueueVoidItemPrints(
      order: voidedOrder,
      item: voidedItem,
      qty: voidedQty,
      voidedBy: voidedBy,
      reason: reason,
      voidedAt: now,
    );
  }

  /// Pisahkan [qty] unit dari baris [item] di dalam transaksi aktif [txn].
  Future<OrderItem> _splitLineTx(
      DatabaseExecutor txn, OrderItem item, int qty, DateTime now) async {
    if (qty >= item.qty || qty < 1) return item; // tak perlu split
    final newItem = OrderItem(
      id: Ulid.generate(),
      orderId: item.orderId,
      productId: item.productId,
      productName: item.productName,
      categoryId: item.categoryId,
      menuKind: item.menuKind,
      qty: qty,
      price: item.price,
      destination: item.destination,
      itemStatus:
          item.itemStatus, // status masak terjaga → tak cetak dapur ulang
      notes: item.notes,
      addons: item.addons,
      waiterName: item.waiterName,
      isAdditional: item.isAdditional,
      createdAt: now,
      updatedAt: now,
    );
    await txn.update(
      'order_items',
      {'qty': item.qty - qty, 'updated_at': now.toIso8601String()},
      where: 'id = ?',
      whereArgs: [item.id],
    );
    await txn.insert('order_items', newItem.toMap());
    return newItem;
  }

  /// Pisahkan [qty] unit dari baris [itemId] menjadi baris BARU pada order yang
  /// sama (mempertahankan status masak, notes, dst), lalu kurangi baris asal.
  /// Kembalikan id baris hasil pisah. Bila [qty] >= qty baris, tak ada split →
  /// kembalikan [itemId] apa adanya (operasi berlaku ke baris utuh).
  Future<String> _splitLine(String itemId, int qty) async {
    final item = await _getOrderItem(itemId);
    if (item == null) throw Exception('Item tidak ditemukan');
    if (qty >= item.qty || qty < 1) return itemId; // tak perlu split
    final db = await _db.database;
    final now = DateTime.now();
    late final OrderItem created;
    await db.transaction((txn) async {
      created = await _splitLineTx(txn, item, qty, now);
    });
    return created.id;
  }

  /// Outbox: audit void item ke cloud (entityType 'order_item_void').
  /// [voidQty] = jumlah unit yang di-void (default: seluruh qty baris).
  Future<void> _enqueueOrderItemVoid(
      Order order, OrderItem item, String voidedBy, String reason, DateTime now,
      {int? voidQty, String? eventId, DatabaseExecutor? executor}) async {
    final q = voidQty ?? item.qty;
    final id = eventId ?? Ulid.generate();
    await _sync.enqueue(
      entityType: 'order_item_void',
      entityId: id,
      operation: 'create',
      executor: executor,
      payload: {
        'event_id': id,
        'local_id': item.id,
        'order_id': order.id,
        'table_number': order.tableNumber,
        'product_name': item.productName,
        'menu_kind': item.menuKind,
        'qty': q,
        'price': item.price,
        'subtotal': item.price * q,
        'category_id': item.categoryId,
        'waiter_name': item.waiterName,
        'voided_by': voidedBy, // manager/SVP yang mengotorisasi
        'void_reason': reason,
        'voided_at': _isoUtc(now), // UTC + Z
      },
    );
  }

  Future<void> _requireCompletePaymentHistory(
      dynamic txn, String orderId, double paidAmount) async {
    final rows = await txn.rawQuery(
        'SELECT COALESCE(SUM(amount), 0) AS amount FROM payments WHERE order_id = ?',
        [orderId]);
    final recorded = (rows.single['amount'] as num).toDouble();
    if (!paidAmount.isFinite || (recorded - paidAmount).abs() > 0.01) {
      throw Exception('Rincian pembayaran sebelumnya belum lengkap. '
          'Periksa pembayaran sebelum melanjutkan pembayaran.');
    }
  }

  // ==================== PAYMENT ====================

  Future<Map<String, dynamic>> processPayment({
    required String orderId,
    required String paymentMethod,
    required double paidAmount,
    String? createdBy,
  }) async {
    final db = await _db.database;
    final now = DateTime.now();

    final order = await getOrderById(orderId);
    if (order == null) throw Exception('Order tidak ditemukan');
    if (order.isHolding == 1) throw Exception(_holdingOrderDeniedMsg);
    if (order.isPaid) throw Exception('Tagihan sudah lunas');

    // Check for active shift
    final shift = await _getActiveShift();
    if (shift == null) throw Exception('Shift kasir belum dibuka');

    final remaining = order.remaining;
    if (paidAmount < remaining) {
      throw Exception('Jumlah bayar kurang');
    }

    final change = paidAmount - remaining;
    final totalPaid = order.paidAmount + remaining;

    final payment = Payment(
      id: Ulid.generate(),
      orderId: orderId,
      amount: remaining,
      paymentMethod: paymentMethod,
      createdBy: createdBy ?? '',
      createdAt: now,
    );

    final transaction = Transaction(
      id: Ulid.generate(),
      orderId: orderId,
      totalAmount: order.totalAmount,
      paymentMethod: paymentMethod,
      status: 'completed',
      transactionDate: now,
      createdBy: createdBy,
      createdAt: now,
      updatedAt: now,
    );

    // Fetch order items before transaction to avoid locking _db inside txn
    final orderItems = await getOrderItems(orderId);

    await db.transaction((txn) async {
      final current =
          (await txn.query('orders', where: 'id = ?', whereArgs: [orderId]))
              .single;
      if ((current['paid_amount'] as num).toDouble() != order.paidAmount ||
          (current['total_amount'] as num).toDouble() != order.totalAmount) {
        throw Exception('Tagihan berubah. Muat ulang sebelum membayar.');
      }
      await _requireCompletePaymentHistory(txn, orderId, order.paidAmount);
      // KLAIM ATOMIK: tandai lunas hanya bila belum lunas. Transaksi SQLite
      // ter-serialize, jadi pembayaran bersamaan kedua akan dapat 0 baris →
      // batalkan agar tidak dobel catat (anti race saat transaksi padat).
      final claimed = await txn.rawUpdate(
        "UPDATE orders SET payment_status='paid', paid_amount=?, "
        "order_status='served', updated_at=? "
        "WHERE id=? AND payment_status != 'paid'",
        [totalPaid, now.toIso8601String(), orderId],
      );
      if (claimed == 0) {
        throw Exception('Tagihan sudah lunas');
      }

      // Insert payment — HANYA bila ada nominal (>0). Order total 0 (mis.
      // diskon 100%) tak punya pembayaran; tabel payments meng-CHECK amount>0.
      // Transaksi tetap dicatat (total 0) & order ditandai lunas, konsisten
      // dengan alur Kompliment (order gratis tanpa baris payment).
      if (remaining > 0) {
        await txn.insert('payments', payment.toMap());
      }

      // Insert transaction
      await txn.insert('transactions', transaction.toMap());

      // Insert transaction items
      for (final item in orderItems) {
        await txn.insert(
          'transaction_items',
          TransactionItem(
            id: Ulid.generate(),
            transactionId: transaction.id,
            productId: item.productId ?? '',
            quantity: item.qty,
            price: item.price,
          ).toMap(),
        );
      }

      // Update all items to served
      await txn.update(
        'order_items',
        {
          'item_status': 'served',
          'updated_at': now.toIso8601String(),
        },
        where: 'order_id = ?',
        whereArgs: [orderId],
      );

      // Free table
      await txn.update(
        'tables',
        {'status': 'available', 'updated_at': now.toIso8601String()},
        where: 'table_number = ?',
        whereArgs: [order.tableNumber],
      );
    });

    // Outbox: kirim transaksi ke cloud dengan breakdown penjualan/pajak/charge.
    //
    // Bila order sudah punya pembayaran sebelumnya (uang muka reservasi,
    // bayar sebagian), payments[] HARUS memuat semuanya — bukan hanya
    // pelunasan barusan. Tanpa ini cloud melihat transaksi 200.000 yang
    // "dibayar" 100.000 tunai, dan baris reservasi_dp yang menjadi dasar
    // pengecualian kas hari kunjungan hilang.
    final payRows = await db.query(
      'payments',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'created_at ASC',
    );
    final paymentsList = payRows.length > 1
        ? payRows
            .map((r) => {
                  'payment_method': r['payment_method'],
                  'amount': (r['amount'] as num).toDouble(),
                  'payment_note': r['payment_note'],
                  'created_at': _isoUtcStr(r['created_at'] as String),
                })
            .toList()
        : null;
    await _enqueueTransaction(
      transaction: transaction,
      order: order,
      items: orderItems,
      paymentMethod: paymentMethod,
      paidAmount: paidAmount,
      changeAmount: change,
      cashierId: createdBy ?? '',
      payments: paymentsList,
    );

    // Sync status order terbaru (kini 'paid') ke cloud
    await _enqueueOrder(orderId, 'upsert');
    notifyDataChanged('order_paid');

    return {
      'order_id': orderId,
      'total_amount': order.totalAmount,
      'remaining': remaining,
      'paid_amount': paidAmount,
      'change': change,
      'payment_status': 'paid',
      // Metode bayar terpilih — dipakai struk cetak pertama
      // (ReceiptData.fromPaymentResult). Tanpa ini struk selalu tercetak 'Tunai'.
      'payment_method': paymentMethod,
      'payment': payment,
      'transaction': transaction,
    };
  }

  /// Bangun payload transaksi untuk cloud dengan pemisahan jelas:
  /// subtotal (penjualan bersih), charges[] (tiap tambahan), tax_amount
  /// (charge persentase), other_charges_total (charge fixed), total.
  Future<void> _enqueueTransaction({
    required Transaction transaction,
    required Order order,
    required List<OrderItem> items,
    required String paymentMethod,
    required double paidAmount,
    required double changeAmount,
    required String cashierId,
    List<Map<String, dynamic>>? payments,
  }) async {
    try {
      final charges = await getOrderCharges(order.id);

      // Rincian metode pembayaran (gabung bayar / split bill multi-metode).
      // Selalu kirim payments[] agar bentuk payload konsisten di cloud.
      final payList = (payments == null || payments.isEmpty)
          ? [
              {
                'payment_method': paymentMethod,
                'amount': paidAmount,
                'payment_note': null,
                'created_at': _isoUtc(transaction.transactionDate),
              }
            ]
          : payments;
      final distinctMethods = payList.map((p) => p['payment_method']).toSet();
      final effectiveMethod =
          distinctMethods.length > 1 ? 'mixed' : paymentMethod;
      final cashAmount = payList
          .where((p) => p['payment_method'] == 'cash')
          .fold<double>(0, (s, p) => s + (p['amount'] as num).toDouble());

      final subtotal = items.fold(0.0, (sum, i) => sum + i.subtotal);
      double taxTotal = 0; // charge persentase (pajak/PB1)
      double otherChargesTotal = 0; // charge fixed (kemasan, dll)
      for (final c in charges) {
        if (c.chargeType == 'percentage') {
          taxTotal += c.appliedAmount;
        } else {
          otherChargesTotal += c.appliedAmount;
        }
      }

      await _sync.enqueue(
        entityType: 'transaction',
        entityId: transaction.id,
        operation: 'create',
        payload: {
          'local_id': transaction.id,
          'order_id': order.id,
          // Pemisahan uang yang jelas:
          'subtotal': subtotal, // penjualan bersih (sebelum pajak/charge)
          'tax_amount': taxTotal, // pajak (charge persentase)
          'other_charges_total': otherChargesTotal, // tambahan lain (fixed)
          'charges': charges
              .map((c) => {
                    'name': c.name,
                    'charge_type': c.chargeType,
                    'value': c.value,
                    'amount': c.appliedAmount,
                  })
              .toList(),
          'total_amount': order.totalAmount, // grand total
          'payment_method': effectiveMethod, // 'mixed' bila >1 metode
          'cash_amount': cashAmount, // total tunai (gabung bayar)
          'change_amount': changeAmount,
          'payments': payList, // rincian tiap metode + nominal
          'cashier_name': cashierId, // kasir pemroses bayar
          'created_by': cashierId,
          'orderer_name': _orderersLabel(items, order), // label pemesan = struk
          // Order dari reservasi: cloud menutup reservasinya begitu transaksi
          // ini tersinkron. Uang mukanya ada di payments[] bermetode reservasi_dp.
          if (order.reservationId != null && order.reservationId!.isNotEmpty)
            'reservation_id': order.reservationId,
          'items': items
              .map((i) => {
                    'id': i.id,
                    if (i.productId != null) 'product_id': i.productId,
                    'product_name': i.productName,
                    'menu_kind': i.menuKind,
                    'quantity': i.qty,
                    'price': i.price,
                    'subtotal': i.subtotal,
                    'waiter_name': i.waiterName, // pemesan item ini
                  })
              .toList(),
          // Waktu transaksi ASLI (saat pembayaran), bukan saat sync. Untuk
          // transaksi offline/tertunda, backend WAJIB pakai ini — bukan waktu
          // terima. UTC + 'Z' agar tidak tergeser. created_at untuk kompatibilitas.
          'transaction_date': _isoUtc(transaction.transactionDate),
          'created_at': _isoUtc(transaction.createdAt),
        },
      );
    } catch (e) {
      debugPrint('enqueueTransaction error: $e');
    }
  }

  Future<Map<String, dynamic>> splitBillPayment({
    required String orderId,
    required double amount,
    required String paymentMethod,
    String? note,
    String? createdBy,
  }) async {
    final db = await _db.database;
    final now = DateTime.now();

    final order = await getOrderById(orderId);
    if (order == null) throw Exception('Order tidak ditemukan');
    if (order.isHolding == 1) throw Exception(_holdingOrderDeniedMsg);
    if (order.isPaid) throw Exception('Tagihan sudah lunas');

    // Sama seperti processPayment: tolak bila tak ada shift aktif. Tanpa ini,
    // pembayaran (mis. dari kasir station yang statusnya basi) bisa tercatat
    // di celah waktu antar shift dan tidak pernah masuk laporan shift mana pun.
    final shift = await _getActiveShift();
    if (shift == null) throw Exception('Shift kasir belum dibuka');

    // Items diambil sebelum txn untuk payload sync (jika lunas)
    final splitItems = await getOrderItems(orderId);
    Transaction? completedTx;
    late double effAmount; // jumlah yang benar-benar tercatat (clamp ke sisa)
    late double newPaidAmount;
    late String newPaymentStatus;

    await db.transaction((txn) async {
      // Baca ulang saldo terkini DI DALAM txn (anti lost-update saat 2 bayar
      // parsial bersamaan). SQLite men-serialize transaksi.
      final rows = await txn.query(
        'orders',
        columns: ['paid_amount', 'payment_status', 'total_amount'],
        where: 'id = ?',
        whereArgs: [orderId],
        limit: 1,
      );
      if (rows.isEmpty) throw Exception('Order tidak ditemukan');
      if (rows.first['payment_status'] == 'paid') {
        throw Exception('Tagihan sudah lunas');
      }
      final curPaid = (rows.first['paid_amount'] as num).toDouble();
      await _requireCompletePaymentHistory(txn, orderId, curPaid);
      final total = (rows.first['total_amount'] as num).toDouble();
      final sisa = total - curPaid;
      effAmount = amount > sisa ? sisa : amount;
      if (effAmount < 0) effAmount = 0;
      newPaidAmount = curPaid + effAmount;
      newPaymentStatus = newPaidAmount >= total ? 'paid' : 'partial';

      // Catat pembayaran HANYA bila ada nominal (>0). Order total 0 (diskon
      // 100%) → effAmount 0; tabel payments meng-CHECK amount>0. Order tetap
      // ditandai lunas & transaksi tetap dicatat di bawah.
      if (effAmount > 0) {
        await txn.insert('payments', {
          'id': Ulid.generate(),
          'order_id': orderId,
          'amount': effAmount,
          'payment_method': paymentMethod,
          'payment_note': note,
          'created_by': createdBy ?? '',
          'created_at': now.toIso8601String(),
        });
      }

      await txn.update(
        'orders',
        {
          'paid_amount': newPaidAmount,
          'payment_status': newPaymentStatus,
          'updated_at': now.toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [orderId],
      );

      // If fully paid, complete the order
      if (newPaymentStatus == 'paid') {
        final transaction = Transaction(
          id: Ulid.generate(),
          orderId: orderId,
          totalAmount: order.totalAmount,
          paymentMethod: paymentMethod,
          status: 'completed',
          transactionDate: now,
          createdBy: createdBy,
          createdAt: now,
          updatedAt: now,
        );
        completedTx = transaction;
        await txn.insert('transactions', transaction.toMap());

        await txn.update(
          'orders',
          {
            'order_status': 'served',
            'updated_at': now.toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [orderId],
        );

        await txn.update(
          'order_items',
          {
            'item_status': 'served',
            'updated_at': now.toIso8601String(),
          },
          where: 'order_id = ?',
          whereArgs: [orderId],
        );

        await txn.update(
          'tables',
          {'status': 'available', 'updated_at': now.toIso8601String()},
          where: 'table_number = ?',
          whereArgs: [order.tableNumber],
        );
      }
    });

    // Outbox: kirim transaksi ke cloud saat order lunas via split bill
    if (completedTx != null) {
      // Kumpulkan semua pembayaran parsial (gabung bayar: mis. QRIS + Cash)
      final payRows = await db.query(
        'payments',
        where: 'order_id = ?',
        whereArgs: [orderId],
        orderBy: 'created_at ASC',
      );
      final paymentsList = payRows
          .map((r) => {
                'payment_method': r['payment_method'],
                'amount': (r['amount'] as num).toDouble(),
                'payment_note': r['payment_note'],
                'created_at': _isoUtcStr(r['created_at'] as String),
              })
          .toList();

      await _enqueueTransaction(
        transaction: completedTx!,
        order: order,
        items: splitItems,
        paymentMethod: paymentMethod,
        paidAmount: order.totalAmount,
        changeAmount: 0,
        cashierId: createdBy ?? '',
        payments: paymentsList,
      );
    }

    // Sync status order terbaru ke cloud
    await _enqueueOrder(orderId, 'upsert');
    notifyDataChanged('order_paid');

    return {
      'order_id': orderId,
      'amount_paid': effAmount,
      'remaining': order.totalAmount - newPaidAmount,
      'payment_status': newPaymentStatus,
    };
  }

  // ==================== DISCOUNT ====================

  Future<void> applyDiscount({
    required String orderId,
    required String chargeType,
    required double value,
    String note = '',
  }) async {
    if (chargeType != 'percentage' && chargeType != 'fixed') {
      throw Exception('charge_type harus percentage atau fixed');
    }
    if (value <= 0) throw Exception('Nilai diskon harus lebih dari 0');
    if (chargeType == 'percentage' && value > 100) {
      throw Exception('Tidak boleh lebih dari 100');
    }

    final order = await getOrderById(orderId);
    if (order == null) throw Exception('Order tidak ditemukan');
    if (order.isHolding == 1) throw Exception(_holdingOrderDeniedMsg);
    if (order.isPaid) throw Exception('Order sudah dibayar');
    if (order.paidAmount > 0) {
      throw Exception('Diskon tidak bisa setelah ada pembayaran');
    }

    final items = await getOrderItems(orderId);
    final subtotal = items.fold(0.0, (sum, item) => sum + item.subtotal);
    if (subtotal <= 0) throw Exception('Total order sudah nol');

    // Selaras app-pos: buang diskon/kompliment manual lama agar tidak menumpuk.
    await _db.delete(
      'order_additional_charges',
      where:
          "order_id = ? AND charge_id IS NULL AND name IN ('Diskon', 'Kompliment')",
      whereArgs: [orderId],
    );

    // Diskon dihitung dari subtotal (sebelum pajak/service), dibulatkan & dibatasi.
    double discountAbs =
        chargeType == 'percentage' ? subtotal * value / 100 : value;
    discountAbs = discountAbs.roundToDouble();
    if (discountAbs <= 0) throw Exception('Nilai diskon tidak valid');
    if (discountAbs > subtotal) discountAbs = subtotal;

    final now = DateTime.now();
    await _db.insert('order_additional_charges', {
      'order_id': orderId,
      'charge_id': null, // Manual discount
      'name': 'Diskon',
      'charge_type': chargeType,
      'value': value,
      'applied_amount': -discountAbs,
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });

    // Simpan catatan diskon (mis. "member") untuk dikirim ke cloud.
    await _db.update(
      'orders',
      {'discount_note': note.isEmpty ? null : note},
      where: 'id = ?',
      whereArgs: [orderId],
    );

    // Hitung ULANG pajak/charge otomatis atas basis SETELAH diskon (bukan
    // sekadar recalc total). Tanpa ini pajak tetap atas subtotal kotor →
    // diskon penuh menyisakan pajak. Diskon manual (charge_id NULL) dipertahankan.
    await _reapplyAutoChargesAndRecalc(orderId);

    // Sync order (total kini sudah didiskon) ke cloud — selaras app-pos
    // yang memanggil enqueueOrderSync setelah diskon diterapkan.
    await _enqueueOrder(orderId, 'upsert');
    notifyDataChanged('order_updated');
  }

  // ==================== COMPLIMENT ORDER ====================

  Future<void> complimentOrder({
    required String orderId,
    required String complimentBy,
    String reason = '',
    String? createdBy,
  }) async {
    final db = await _db.database;
    final now = DateTime.now();

    final order = await getOrderById(orderId);
    if (order == null) throw Exception('Order tidak ditemukan');
    if (order.isHolding == 1) throw Exception(_holdingOrderDeniedMsg);
    if (order.isPaid) throw Exception('Order sudah dibayar');
    if (order.isVoided) throw Exception('Order sudah di-void');
    if (order.paidAmount > 0) {
      throw Exception('Kompliment tidak bisa setelah ada pembayaran');
    }

    // Subtotal dari item (sebelum charge). Kompliment = gratiskan seluruh subtotal.
    final items = await getOrderItems(orderId);
    final subtotal = items.fold(0.0, (sum, i) => sum + i.subtotal);

    final transaction = Transaction(
      id: Ulid.generate(),
      orderId: orderId,
      totalAmount: 0,
      paymentMethod: 'compliment',
      status: 'completed',
      transactionDate: now,
      createdBy: createdBy,
      createdAt: now,
      updatedAt: now,
    );

    await db.transaction((txn) async {
      await txn.insert('transactions', transaction.toMap());

      // Selaras app-pos: catat kompliment sebagai charge negatif sebesar subtotal
      // (hapus semua charge lain dulu — pajak/service ikut digratiskan) agar
      // breakdown uang konsisten: subtotal + (-subtotal) = 0.
      await txn.delete('order_additional_charges',
          where: 'order_id = ?', whereArgs: [orderId]);
      if (subtotal > 0) {
        await txn.insert('order_additional_charges', {
          'order_id': orderId,
          'charge_id': null,
          'name': 'Kompliment',
          'charge_type': 'fixed',
          'value': subtotal,
          'applied_amount': -subtotal,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        });
      }

      await txn.update(
        'orders',
        {
          'total_amount': 0,
          'paid_amount': 0,
          'payment_status': 'paid',
          'order_status': 'served',
          'compliment_by': complimentBy,
          'compliment_reason': reason.isEmpty ? null : reason,
          'complimented_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [orderId],
      );

      await txn.update(
        'tables',
        {'status': 'available', 'updated_at': now.toIso8601String()},
        where: 'table_number = ?',
        whereArgs: [order.tableNumber],
      );
    });

    // Outbox: kirim transaksi compliment (total 0) ke cloud. _enqueueTransaction
    // membaca ulang charges (termasuk Kompliment negatif) sehingga breakdown benar.
    await _enqueueTransaction(
      transaction: transaction,
      order: order,
      items: items,
      paymentMethod: 'compliment',
      paidAmount: 0,
      changeAmount: 0,
      cashierId: createdBy ?? '',
    );

    // Sync status order (compliment, total 0) ke cloud
    await _enqueueOrder(orderId, 'upsert');
    notifyDataChanged('order_paid');
  }

  // ==================== MOVE TABLE ====================

  Future<void> moveOrderToTable({
    required String orderId,
    required String newTableNumber,
    String waiterName = '',
  }) async {
    final now = DateTime.now();
    final order = await getOrderById(orderId);
    if (order == null) throw Exception('Order tidak ditemukan');
    if (order.isHolding == 1) throw Exception(_holdingOrderDeniedMsg);

    // Meja tujuan tidak boleh punya order aktif lain: dua order pada satu
    // meja membuat order lama TERSEMBUNYI dari tampilan meja (view hanya
    // menampilkan satu order per meja) → tagihannya bisa tak pernah ditagih.
    final existing = await getOrderByTable(newTableNumber);
    if (existing != null && existing.id != orderId) {
      throw Exception(
          'Meja $newTableNumber sudah ada pesanan aktif — gunakan Gabung Meja');
    }

    final db = await _db.database;
    await db.transaction((txn) async {
      // Update order table
      await txn.update(
        'orders',
        {
          'table_number': newTableNumber,
          'updated_at': now.toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [orderId],
      );

      // Free old table
      await txn.update(
        'tables',
        {'status': 'available', 'updated_at': now.toIso8601String()},
        where: 'table_number = ?',
        whereArgs: [order.tableNumber],
      );

      // Occupy new table
      await txn.update(
        'tables',
        {'status': 'occupied', 'updated_at': now.toIso8601String()},
        where: 'table_number = ?',
        whereArgs: [newTableNumber],
      );
    });

    // Sync order (nomor meja baru) ke cloud
    await _enqueueOrder(orderId, 'upsert');
    notifyDataChanged('order_updated');
  }

  /// Gabung order [sourceOrderId] ke [targetOrderId]: pindahkan semua item ke
  /// target, tutup order source (kosong), bebaskan meja source, lalu hitung
  /// ulang pajak/total target atas subtotal gabungan.
  Future<void> mergeOrders({
    required String targetOrderId,
    required String sourceOrderId,
  }) async {
    if (targetOrderId == sourceOrderId) {
      throw Exception('Tidak bisa gabung ke meja yang sama');
    }
    final target = await getOrderById(targetOrderId);
    final source = await getOrderById(sourceOrderId);
    if (target == null || source == null) {
      throw Exception('Order tidak ditemukan');
    }
    if (target.isHolding == 1 || source.isHolding == 1) {
      throw Exception(_holdingOrderDeniedMsg);
    }
    if (target.isPaid || source.isPaid) {
      throw Exception('Order sudah dibayar, tak bisa digabung');
    }
    if (target.isVoided || source.isVoided) {
      throw Exception('Order sudah dibatalkan');
    }
    // Order dengan pembayaran SEBAGIAN (split bill) tak boleh digabung: source
    // akan ditutup (total & paid_amount dinolkan) tanpa memindahkan kreditnya
    // ke target, sehingga uang yang sudah dibayar tamu hilang dari tagihan
    // (tamu ditagih ulang) sekaligus tetap terhitung sebagai penjualan shift.
    if (target.paidAmount > 0 || source.paidAmount > 0) {
      throw Exception('Order dengan pembayaran sebagian tidak bisa digabung');
    }

    final db = await _db.database;
    final now = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      // Pindahkan item source -> target
      await txn.update(
          'order_items', {'order_id': targetOrderId, 'updated_at': now},
          where: 'order_id = ?', whereArgs: [sourceOrderId]);
      // Tutup order source: kosong, ditandai gabungan (keluar dari daftar aktif).
      await txn.update(
        'orders',
        {
          'total_amount': 0,
          'paid_amount': 0,
          'basket_size': 0,
          'is_merged': 1,
          'merged_from': targetOrderId,
          'payment_status': 'paid',
          'order_status': 'served',
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [sourceOrderId],
      );
      // Bebaskan meja source
      await txn.update('tables', {'status': 'available', 'updated_at': now},
          where: 'table_number = ?', whereArgs: [source.tableNumber]);
      // Hapus charge OTOMATIS target (pajak/service — dihitung ulang di bawah)
      // TANPA menyentuh diskon/kompliment MANUAL (charge_id NULL) target, agar
      // otorisasi diskon yang sudah diberikan tidak lenyap diam-diam saat
      // gabung meja. Source ditutup — semua chargenya (termasuk manual) dibuang.
      await txn.delete('order_additional_charges',
          where: 'order_id = ? AND charge_id IS NOT NULL',
          whereArgs: [targetOrderId]);
      await txn.delete('order_additional_charges',
          where: 'order_id = ?', whereArgs: [sourceOrderId]);
    });

    // Terapkan ulang pajak/biaya otomatis pada subtotal gabungan + recalc total.
    await _applyAutoCharges(targetOrderId);
    await _enqueueOrder(targetOrderId, 'upsert');
    await _enqueueOrder(sourceOrderId, 'upsert');
    notifyDataChanged('order_updated');
  }

  /// Order aktif (belum bayar, belum void, bukan hasil-gabung) di meja LAIN —
  /// untuk dipilih saat menggabung meja.
  Future<List<Order>> getMergeableOrders(String excludeTableNumber) async {
    final results = await _db.query(
      'orders',
      where:
          "payment_status != 'paid' AND voided_at IS NULL AND is_merged = 0 AND is_holding = 0 AND table_number != ?",
      whereArgs: [excludeTableNumber],
      orderBy: 'CAST(table_number AS INTEGER) ASC, table_number ASC',
    );
    return results.map((m) => Order.fromMap(m)).toList();
  }

  /// Pindahkan item terpilih [itemIds] dari order asalnya ke order aktif
  /// [targetOrderId] (meja lain). Item DIPINDAH (re-parent order_id), sehingga
  /// status masak & tiket dapur TIDAK diulang. Bila order asal jadi kosong,
  /// meja asal dibebaskan. Pajak/total kedua order dihitung ulang.
  Future<void> transferItemsToOrder({
    required List<String> itemIds,
    required String targetOrderId,
    String movedBy = '',
  }) async {
    if (itemIds.isEmpty) throw Exception('Tidak ada item dipilih');

    final firstItem = await _getOrderItem(itemIds.first);
    if (firstItem == null) throw Exception('Item tidak ditemukan');
    final sourceOrderId = firstItem.orderId;
    if (sourceOrderId == targetOrderId) {
      throw Exception('Meja tujuan sama dengan meja asal');
    }
    final source = await getOrderById(sourceOrderId);
    final target = await getOrderById(targetOrderId);
    if (source == null || target == null) {
      throw Exception('Order tidak ditemukan');
    }
    if (source.isHolding == 1) {
      throw Exception(
          'Item di Meja Titipan wajib ditarik lewat fitur Tarik dari Titipan');
    }
    if (target.isHolding == 1) {
      throw Exception(
          'Menitipkan item wajib lewat fitur Titip ke Meja Titipan');
    }
    if (source.isPaid || source.isVoided) {
      throw Exception('Order asal tidak aktif');
    }
    if (target.isPaid || target.isVoided) {
      throw Exception('Meja tujuan tidak aktif');
    }
    // Order asal dengan pembayaran SEBAGIAN tak boleh jadi sumber pindah/titip:
    // bila jadi kosong, order asal ditutup (total dinolkan) TANPA memindahkan
    // kredit paid_amount-nya ke tujuan — uang yang sudah dibayar tamu hilang
    // dari tagihan (ditagih ulang) sekaligus tetap terhitung sbg penjualan shift.
    if (source.paidAmount > 0) {
      throw Exception(
          'Order asal sudah ada pembayaran sebagian, tidak bisa dipindah');
    }

    final db = await _db.database;
    final now = DateTime.now();
    final placeholders = List.filled(itemIds.length, '?').join(',');

    var sourceEmpty = false;
    await db.transaction((txn) async {
      // Re-parent HANYA item terpilih yang memang milik order asal.
      await txn.update(
        'order_items',
        {'order_id': targetOrderId, 'updated_at': now.toIso8601String()},
        where: 'id IN ($placeholders) AND order_id = ?',
        whereArgs: [...itemIds, sourceOrderId],
      );

      final cntRows = await txn.rawQuery(
        'SELECT COUNT(*) AS c FROM order_items WHERE order_id = ?',
        [sourceOrderId],
      );
      sourceEmpty = ((cntRows.first['c'] as int?) ?? 0) == 0;

      if (sourceEmpty) {
        // Order asal kosong → keluarkan dari daftar aktif + bebaskan meja.
        await txn.update(
          'orders',
          {
            'total_amount': 0,
            'basket_size': 0,
            'is_merged': 1,
            'merged_from': targetOrderId,
            'payment_status': 'paid',
            'order_status': 'served',
            'updated_at': now.toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [sourceOrderId],
        );
        await txn.update('tables',
            {'status': 'available', 'updated_at': now.toIso8601String()},
            where: 'table_number = ?', whereArgs: [source.tableNumber]);
      }

      // Pastikan meja tujuan occupied.
      await txn.update(
          'tables', {'status': 'occupied', 'updated_at': now.toIso8601String()},
          where: 'table_number = ?', whereArgs: [target.tableNumber]);
    });

    // Recalc pajak/total (pertahankan diskon manual). Source hanya bila tak kosong.
    if (!sourceEmpty) await _reapplyAutoChargesAndRecalc(sourceOrderId);
    await _reapplyAutoChargesAndRecalc(targetOrderId);

    await _enqueueOrder(sourceOrderId, 'upsert');
    await _enqueueOrder(targetOrderId, 'upsert');
    notifyDataChanged('order_updated');
  }

  // ==================== MEJA TITIPAN (parked check) ====================

  static const String holdingTableLabel = 'Titipan';

  /// Batas maksimum umur item di Meja Titipan agar makanan tidak mengendap
  /// lintas hari lalu dijual ulang (lewat batas wajib di-Void waste).
  static const Duration maxHoldingAge = Duration(hours: 12);

  static const String _holdingOrderDeniedMsg =
      'Meja Titipan tidak bisa diproses langsung — tarik item ke meja tamu aktif terlebih dahulu';

  /// Order "Meja Titipan" yang aktif (is_holding=1, belum bayar). Dibuat bila
  /// belum ada — order KOSONG (tanpa item → tak memicu cetak dapur). Persisten:
  /// tetap terbuka walau kosong, dipakai ulang untuk titipan berikutnya.
  Future<Order> _getOrCreateHoldingOrder({DatabaseExecutor? executor}) async {
    final db = executor ?? await _db.database;
    final existing = await db.query(
      'orders',
      where:
          "is_holding = 1 AND payment_status != 'paid' AND voided_at IS NULL",
      orderBy: 'created_at ASC',
      limit: 1,
    );
    if (existing.isNotEmpty) return Order.fromMap(existing.first);

    final now = DateTime.now();
    final order = Order(
      id: Ulid.generate(),
      tableNumber: holdingTableLabel,
      pax: 1,
      basketSize: 0,
      totalAmount: 0,
      paidAmount: 0,
      orderStatus: 'served', // CHECK hanya cooking/ready/served
      paymentStatus: 'unpaid',
      isHolding: 1,
      createdAt: now,
      updatedAt: now,
    );
    await db.insert('orders', order.toMap());
    return order;
  }

  /// Audit aksi Titipan (park/pull) ke cloud — ditulis atomik di dalam
  /// transaksi mutasi item (executor: txn) agar tidak pernah hilang jejak.
  Future<void> _enqueueTitipanAudit({
    required String action, // 'park' (dititip) | 'pull' (ditarik)
    required OrderItem item,
    required String sourceTable,
    required String targetTable,
    required String by,
    required DateTime at,
    String reason = '',
    DatabaseExecutor? executor,
  }) async {
    // Audit mencatat aksi, bukan hanya snapshot item. Dua aksi pada item
    // yang sama saat offline harus memiliki entri outbox berbeda.
    final eventId = Ulid.generate();
    await _sync.enqueue(
      entityType: 'order_item_titipan',
      entityId: eventId,
      operation: 'create',
      executor: executor,
      payload: {
        'event_id': eventId,
        'local_id': item.id,
        'action': action,
        'product_name': item.productName,
        'menu_kind': item.menuKind,
        'qty': item.qty,
        'price': item.price,
        'subtotal': item.subtotal,
        'category_id': item.categoryId,
        'source_table': sourceTable,
        'target_table': targetTable,
        'by': by, // authorizer (park) / kasir (pull)
        'reason': reason,
        'at': _isoUtc(at),
      },
    );
  }

  /// Pindahkan [qty] unit item [itemId] ke order aktif [targetOrderId] (meja
  /// lain). [qty] null/penuh → seluruh baris; sebagian → split baris dulu.
  /// Guard order asal untuk pindah item — dipanggil SEBELUM _splitLine
  /// agar operasi yang bakal ditolak tidak meninggalkan baris item terpecah.
  /// Aturan sama dengan guard di transferItemsToOrder.
  Future<void> _ensureTransferableSource(String sourceOrderId) async {
    final source = await getOrderById(sourceOrderId);
    if (source == null) throw Exception('Order tidak ditemukan');
    if (source.isHolding == 1) {
      throw Exception(
          'Item di Meja Titipan wajib ditarik lewat fitur Tarik dari Titipan');
    }
    if (source.isPaid || source.isVoided) {
      throw Exception('Order asal tidak aktif');
    }
    if (source.paidAmount > 0) {
      throw Exception(
          'Order asal sudah ada pembayaran sebagian, tidak bisa dipindah');
    }
  }

  Future<void> transferItemQty({
    required String itemId,
    int? qty,
    required String targetOrderId,
    String movedBy = '',
  }) async {
    final orig = await _getOrderItem(itemId);
    if (orig == null) throw Exception('Item tidak ditemukan');
    final target = await getOrderById(targetOrderId);
    if (target == null) throw Exception('Order tujuan tidak ditemukan');
    if (target.isHolding == 1) {
      throw Exception(
          'Menitipkan item wajib lewat fitur Titip ke Meja Titipan');
    }
    // Cek guard order asal SEBELUM _splitLine: split terlanjur tersimpan
    // permanen walau transfer kemudian ditolak (baris item terpecah dua).
    await _ensureTransferableSource(orig.orderId);
    final moveId = await _splitLine(itemId, qty ?? orig.qty);
    await transferItemsToOrder(
      itemIds: [moveId],
      targetOrderId: targetOrderId,
      movedBy: movedBy,
    );
  }

  /// Titipkan [qty] unit item [itemId] ke Meja Titipan. Otorisasi manajer di UI.
  /// [qty] null/penuh → seluruh baris; sebagian → split. Split + re-parent +
  /// audit outbox berjalan dalam SATU transaksi SQLite atomik.
  Future<void> parkItem({
    required String itemId,
    int? qty,
    String movedBy = '',
    String reason = '',
  }) async {
    final db = await _db.database;
    final now = DateTime.now();
    late final String sourceOrderId;
    late final String holdingId;
    late final OrderItem parkedItem;
    late final String sourceTableLabel;
    late final String targetTableLabel;
    var sourceEmpty = false;

    await db.transaction((txn) async {
      final holding = await _getOrCreateHoldingOrder(executor: txn);
      holdingId = holding.id;

      final itemRows =
          await txn.query('order_items', where: 'id = ?', whereArgs: [itemId]);
      if (itemRows.isEmpty) throw Exception('Item tidak ditemukan');
      final orig = OrderItem.fromMap(itemRows.first);
      sourceOrderId = orig.orderId;

      final srcRows = await txn
          .query('orders', where: 'id = ?', whereArgs: [sourceOrderId]);
      if (srcRows.isEmpty) throw Exception('Order tidak ditemukan');
      final srcOrder = Order.fromMap(srcRows.first);
      if (srcOrder.isHolding == 1) {
        throw Exception('Item sudah berada di Meja Titipan');
      }
      if (srcOrder.isPaid || srcOrder.isVoided) {
        throw Exception('Order asal tidak aktif');
      }
      if (srcOrder.paidAmount > 0) {
        throw Exception(
            'Order asal sudah ada pembayaran sebagian, tidak bisa dititip');
      }

      final moved = await _splitLineTx(txn, orig, qty ?? orig.qty, now);

      await txn.update(
        'order_items',
        {'order_id': holdingId, 'updated_at': now.toIso8601String()},
        where: 'id = ? AND order_id = ?',
        whereArgs: [moved.id, sourceOrderId],
      );

      final cntRows = await txn.rawQuery(
        'SELECT COUNT(*) AS c FROM order_items WHERE order_id = ?',
        [sourceOrderId],
      );
      sourceEmpty = ((cntRows.first['c'] as int?) ?? 0) == 0;

      if (sourceEmpty) {
        await txn.update(
          'orders',
          {
            'total_amount': 0,
            'basket_size': 0,
            'is_merged': 1,
            'merged_from': holdingId,
            'payment_status': 'paid',
            'order_status': 'served',
            'updated_at': now.toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [sourceOrderId],
        );
        await txn.update('tables',
            {'status': 'available', 'updated_at': now.toIso8601String()},
            where: 'table_number = ?', whereArgs: [srcOrder.tableNumber]);
      }

      parkedItem = moved;
      sourceTableLabel = srcOrder.tableNumber;
      targetTableLabel = holding.tableNumber;

      await txn.insert('order_item_titipan_logs', {
        'id': Ulid.generate(),
        'action': 'park',
        'item_id': moved.id,
        'product_name': moved.productName,
        'qty': moved.qty,
        'price': moved.price,
        'subtotal': moved.price * moved.qty,
        'source_table': srcOrder.tableNumber,
        'target_table': holding.tableNumber,
        'performed_by': movedBy,
        'reason': reason.trim(),
        'performed_at': now.toIso8601String(),
      });

      await _enqueueTitipanAudit(
        action: 'park',
        item: moved,
        sourceTable: srcOrder.tableNumber,
        targetTable: holding.tableNumber,
        by: movedBy,
        reason: reason.trim(),
        at: now,
        executor: txn,
      );
    });

    if (!sourceEmpty) await _reapplyAutoChargesAndRecalc(sourceOrderId);
    await _reapplyAutoChargesAndRecalc(holdingId);
    await _enqueueOrder(sourceOrderId, 'upsert');
    await _enqueueOrder(holdingId, 'upsert');
    notifyDataChanged('order_updated');

    // Cetak slip bukti TITIP MEJA ke printer kasir (+ checker bila opsi aktif).
    await _enqueueTitipanPrint(
      action: 'park',
      item: parkedItem,
      sourceTable: sourceTableLabel,
      targetTable: targetTableLabel,
      performedBy: movedBy,
      reason: reason.trim(),
      performedAt: now,
    );
  }

  /// Item yang sedang dititip (di Meja Titipan). Kosong bila belum ada.
  Future<List<OrderItem>> getHeldItems() async {
    final existing = await _db.query(
      'orders',
      columns: ['id'],
      where:
          "is_holding = 1 AND payment_status != 'paid' AND voided_at IS NULL",
      limit: 1,
    );
    if (existing.isEmpty) return [];
    return getOrderItems(existing.first['id'] as String);
  }

  /// Tarik [qty] unit item titipan [itemId] ke order tamu [targetOrderId] —
  /// tanpa cetak dapur ulang. [qty] null/penuh → seluruh baris; sebagian →
  /// split. Split + re-parent + audit outbox berjalan dalam SATU transaksi
  /// atomik. Item lebih dari [maxHoldingAge] ditolak (wajib Void waste).
  Future<void> pullHeldItem({
    required String itemId,
    int? qty,
    required String targetOrderId,
    String movedBy = '',
  }) async {
    final db = await _db.database;
    final now = DateTime.now();
    late final String holdingId;
    late final OrderItem pulledItem;
    late final String targetTableLabel;

    await db.transaction((txn) async {
      final targetRows = await txn
          .query('orders', where: 'id = ?', whereArgs: [targetOrderId]);
      if (targetRows.isEmpty) {
        throw Exception('Order tujuan tidak ditemukan');
      }
      final target = Order.fromMap(targetRows.first);
      if (target.isHolding == 1) {
        throw Exception(
            'Tujuan tarik titipan harus meja tamu aktif, bukan Meja Titipan');
      }
      if (target.isPaid || target.isVoided) {
        throw Exception('Order tujuan tidak aktif');
      }

      final itemRows =
          await txn.query('order_items', where: 'id = ?', whereArgs: [itemId]);
      if (itemRows.isEmpty) {
        throw Exception('Item titipan tidak ditemukan');
      }
      final orig = OrderItem.fromMap(itemRows.first);
      holdingId = orig.orderId;

      final holdRows =
          await txn.query('orders', where: 'id = ?', whereArgs: [holdingId]);
      if (holdRows.isEmpty || Order.fromMap(holdRows.first).isHolding != 1) {
        throw Exception('Item bukan dari Meja Titipan');
      }

      if (now.difference(orig.updatedAt) > maxHoldingAge) {
        throw Exception(
          'Item titipan sudah melewati ${maxHoldingAge.inHours} jam dan tidak boleh dijual ulang — wajib di-Void (waste) dengan PIN Manager',
        );
      }

      final pulled = await _splitLineTx(txn, orig, qty ?? orig.qty, now);

      await txn.update(
        'order_items',
        {'order_id': targetOrderId, 'updated_at': now.toIso8601String()},
        where: 'id = ?',
        whereArgs: [pulled.id],
      );
      await txn.update(
          'tables', {'status': 'occupied', 'updated_at': now.toIso8601String()},
          where: 'table_number = ?', whereArgs: [target.tableNumber]);

      pulledItem = pulled;
      targetTableLabel = target.tableNumber;

      await txn.insert('order_item_titipan_logs', {
        'id': Ulid.generate(),
        'action': 'pull',
        'item_id': pulled.id,
        'product_name': pulled.productName,
        'qty': pulled.qty,
        'price': pulled.price,
        'subtotal': pulled.price * pulled.qty,
        'source_table': holdingTableLabel,
        'target_table': target.tableNumber,
        'performed_by': movedBy,
        'reason': '',
        'performed_at': now.toIso8601String(),
      });

      await _enqueueTitipanAudit(
        action: 'pull',
        item: pulled,
        sourceTable: holdingTableLabel,
        targetTable: target.tableNumber,
        by: movedBy,
        at: now,
        executor: txn,
      );
    });

    // Recalc: order titipan (tetap terbuka) + order tujuan.
    await _reapplyAutoChargesAndRecalc(holdingId);
    await _reapplyAutoChargesAndRecalc(targetOrderId);
    await _enqueueOrder(holdingId, 'upsert');
    await _enqueueOrder(targetOrderId, 'upsert');
    notifyDataChanged('order_updated');

    // Cetak slip bukti AMBIL TITIPAN ke printer kasir (+ checker bila opsi aktif).
    await _enqueueTitipanPrint(
      action: 'pull',
      item: pulledItem,
      sourceTable: holdingTableLabel,
      targetTable: targetTableLabel,
      performedBy: movedBy,
      reason: '',
      performedAt: now,
    );
  }

  // ==================== ACTIVE ORDERS WITH ITEMS (optimized) ====================

  /// Loads active (unpaid, not voided) orders + their items in parallel.
  /// Replaces the N+1 sequential loop used in Kitchen & Waiter screens.
  Future<Map<Order, List<OrderItem>>> getActiveOrdersWithItems() async {
    final orders = await _db.query(
      'orders',
      where:
          "payment_status != 'paid' AND voided_at IS NULL AND is_holding = 0",
      orderBy: 'created_at ASC',
    );
    if (orders.isEmpty) return {};

    final orderList = orders.map((m) => Order.fromMap(m)).toList();

    // Fetch all items in parallel
    final itemFutures = orderList.map((o) => getOrderItems(o.id));
    final itemResults = await Future.wait(itemFutures);

    final result = <Order, List<OrderItem>>{};
    for (var i = 0; i < orderList.length; i++) {
      result[orderList[i]] = itemResults[i];
    }
    return result;
  }

  // ==================== LIST ORDERS ====================

  Future<List<Order>> listOrders({
    int limit = 20,
    int offset = 0,
    String? statusFilter,
  }) async {
    String? where;
    List<Object?>? whereArgs;

    if (statusFilter != null) {
      where = 'payment_status = ? AND voided_at IS NULL AND is_holding = 0';
      whereArgs = [statusFilter];
    } else {
      where = 'voided_at IS NULL AND is_holding = 0';
      whereArgs = null;
    }

    final results = await _db.query(
      'orders',
      where: where,
      whereArgs: whereArgs,
      orderBy: 'created_at DESC',
      limit: limit,
      offset: offset,
    );
    return results.map((m) => Order.fromMap(m)).toList();
  }

  Future<int> countOrders() async {
    final results = await _db.rawQuery(
      "SELECT COUNT(*) as count FROM orders WHERE voided_at IS NULL",
    );
    return results.first['count'] as int;
  }

  // ==================== PAYMENTS HISTORY ====================

  Future<List<Payment>> getOrderPayments(String orderId) async {
    final results = await _db.query(
      'payments',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'created_at DESC',
    );
    return results.map((m) => Payment.fromMap(m)).toList();
  }

  // ==================== ADDITIONAL CHARGES (master) ====================

  Future<List<AdditionalCharge>> getActiveCharges() async {
    final results = await _db.query(
      'additional_charges',
      orderBy: 'name ASC',
    );
    return results.map((m) => AdditionalCharge.fromMap(m)).toList();
  }

  /// Payload biaya tambahan untuk cloud. Cloud memakainya untuk menghitung
  /// total pesanan online PERSIS seperti kasir — tanpa ini nominal QRIS yang
  /// dibayar tamu bisa berbeda dari tagihan yang dihitung POS.
  Map<String, dynamic> _chargePayload({
    required String syncId,
    required String name,
    required String chargeType,
    required double value,
    required bool isActive,
  }) =>
      {
        'local_id': syncId,
        'id': syncId,
        'name': name,
        'charge_type': chargeType,
        'value': value,
        'is_active': isActive ? 1 : 0,
        'version': 1,
      };

  Future<void> createAdditionalCharge({
    required String name,
    required String chargeType,
    required double value,
    required bool isActive,
  }) async {
    final now = DateTime.now().toIso8601String();
    final syncId = Ulid.generate();
    await _db.insert('additional_charges', {
      'sync_id': syncId,
      'name': name,
      'charge_type': chargeType,
      'value': value,
      'is_active': isActive ? 1 : 0,
      'created_at': now,
      'updated_at': now,
    });
    await _sync.enqueue(
      entityType: 'additional_charge',
      entityId: syncId,
      operation: 'create',
      payload: _chargePayload(
        syncId: syncId,
        name: name,
        chargeType: chargeType,
        value: value,
        isActive: isActive,
      ),
    );
  }

  Future<void> updateAdditionalCharge({
    required int id,
    required String name,
    required String chargeType,
    required double value,
    required bool isActive,
  }) async {
    // Baris lama (pra-migrasi) bisa belum punya sync_id — beri satu di sini
    // agar perubahannya tetap sampai ke cloud.
    final syncId = await _ensureChargeSyncId(id);
    await _db.update(
      'additional_charges',
      {
        'sync_id': syncId,
        'name': name,
        'charge_type': chargeType,
        'value': value,
        'is_active': isActive ? 1 : 0,
        'updated_at': DateTime.now().toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    await _sync.enqueue(
      entityType: 'additional_charge',
      entityId: syncId,
      operation: 'update',
      payload: _chargePayload(
        syncId: syncId,
        name: name,
        chargeType: chargeType,
        value: value,
        isActive: isActive,
      ),
    );
  }

  Future<String> _ensureChargeSyncId(int id) async {
    final rows = await _db.query('additional_charges',
        columns: ['sync_id'], where: 'id = ?', whereArgs: [id], limit: 1);
    final existing = rows.isEmpty ? null : rows.first['sync_id'] as String?;
    if (existing != null && existing.isNotEmpty) return existing;
    return Ulid.generate();
  }

  /// Kirim ulang SELURUH biaya tambahan ke cloud.
  ///
  /// Dipanggil siklus sync agar cloud selalu punya daftar yang sama dengan
  /// kasir — termasuk baris yang dibuat sebelum fitur ini ada, dan baris pajak
  /// yang ditulis langsung oleh syncTaxFromCloud tanpa lewat method di atas.
  /// Idempoten: cloud meng-upsert per local_id.
  Future<int> enqueueAllAdditionalCharges() async {
    final db = await _db.database;
    final rows = await db.query('additional_charges');
    var sent = 0;
    for (final r in rows) {
      var syncId = r['sync_id'] as String?;
      if (syncId == null || syncId.isEmpty) {
        syncId = Ulid.generate();
        await db.update('additional_charges', {'sync_id': syncId},
            where: 'id = ?', whereArgs: [r['id']]);
      }
      await _sync.enqueue(
        entityType: 'additional_charge',
        entityId: syncId,
        operation: 'update',
        payload: _chargePayload(
          syncId: syncId,
          name: r['name'] as String,
          chargeType: r['charge_type'] as String,
          value: (r['value'] as num).toDouble(),
          isActive: (r['is_active'] as num).toInt() == 1,
        ),
      );
      sent++;
    }
    return sent;
  }

  // ==================== ORDER CHARGES ====================

  Future<List<OrderAdditionalCharge>> getOrderCharges(String orderId) async {
    final results = await _db.query(
      'order_additional_charges',
      where: 'order_id = ?',
      whereArgs: [orderId],
    );
    return results.map((m) => OrderAdditionalCharge.fromMap(m)).toList();
  }

  // ==================== HELPERS ====================

  Future<Product?> _getProduct(String productId) async {
    final results = await _db.query(
      'products',
      where: 'id = ? AND is_deleted = 0',
      whereArgs: [productId],
    );
    if (results.isEmpty) return null;
    return Product.fromMap(results.first);
  }

  Future<OrderItem?> _getOrderItem(String itemId) async {
    final results = await _db.query(
      'order_items',
      where: 'id = ?',
      whereArgs: [itemId],
    );
    if (results.isEmpty) return null;
    return OrderItem.fromMap(results.first);
  }

  /// Routing cetak per-printer: tiap printer mencetak item dari KATEGORI yang
  /// dipilihnya (di Pengaturan Printer). Printer ber-role checker mendapat
  /// salinan SELURUH pesanan. Dipanggil dari semua jalur pembuatan order.
  Future<String> _safeOutletName() async {
    try {
      final info = await OutletService().loadOutlet();
      if (info.name.trim().isNotEmpty) return info.name.trim();
    } catch (_) {}
    return 'POS Resto';
  }

  PrinterDevice _pickCashierPrinter(List<PrinterDevice> saved) {
    final cashiers =
        saved.where((p) => p.hasRole(PrinterRole.cashier)).toList();
    if (cashiers.isNotEmpty) return cashiers.first;
    return saved.firstWhere(
      (p) => !p.hasRole(PrinterRole.checker),
      orElse: () => saved.first,
    );
  }

  Future<void> _enqueueVoidItemPrints({
    required Order order,
    required OrderItem item,
    required int qty,
    required String voidedBy,
    required String reason,
    required DateTime voidedAt,
  }) async {
    try {
      final saved = await _printer.getSavedPrinters();
      if (saved.isEmpty) {
        debugPrint('enqueueVoidItemPrints: tidak ada printer tersimpan.');
        return;
      }
      final outletName = await _safeOutletName();
      final isHolding = order.isHolding == 1;
      final cashier = _pickCashierPrinter(saved);

      // 1. Bukti audit kasir SELALU dicetak (baik void item biasa maupun waste titipan).
      final cashierBytes =
          ReceiptBuilder(paperWidth: cashier.paperCols).buildVoidItemSlip(
        outletName: outletName,
        orderId: order.id,
        tableNumber: order.tableNumber,
        isHolding: isHolding,
        productName: item.productName,
        qty: qty,
        price: item.price,
        voidedBy: voidedBy,
        voidedAt: voidedAt,
        reason: reason,
        addons: item.addons,
        notes: item.notes,
      );
      await PrintQueueService.instance.enqueueForPrinter(
        cashier,
        bytes: cashierBytes,
        label: isHolding
            ? 'VOID TITIPAN: ${item.productName}'
            : 'VOID ITEM Meja ${order.tableNumber}: ${item.productName}',
      );

      // 2. Tiket BATAL / VOID ke Dapur / Bar & Checker (hanya item meja tamu,
      //    dan mengikuti toggle Pengaturan Cetakan).
      if (isHolding) return;
      final options = await PrintOptionsService.instance.load();
      if (!options.printVoidToKitchen) return;

      var routedStation = false;
      for (final p in saved) {
        if (p.hasRole(PrinterRole.checker)) {
          final bytes =
              ReceiptBuilder(paperWidth: p.paperCols).buildKitchenVoidTicket(
            orderId: order.id,
            tableNumber: order.tableNumber,
            productName: item.productName,
            qty: qty,
            voidedBy: voidedBy,
            voidedAt: voidedAt,
            printerLabel: 'CHECKER',
            reason: reason,
            addons: item.addons,
            notes: item.notes,
          );
          await PrintQueueService.instance.enqueueForPrinter(
            p,
            bytes: bytes,
            label: 'VOID Meja ${order.tableNumber} (CHECKER)',
          );
          continue;
        }
        if (p.printsCategory(item.categoryId)) {
          final bytes =
              ReceiptBuilder(paperWidth: p.paperCols).buildKitchenVoidTicket(
            orderId: order.id,
            tableNumber: order.tableNumber,
            productName: item.productName,
            qty: qty,
            voidedBy: voidedBy,
            voidedAt: voidedAt,
            printerLabel: p.name.toUpperCase(),
            reason: reason,
            addons: item.addons,
            notes: item.notes,
          );
          await PrintQueueService.instance.enqueueForPrinter(
            p,
            bytes: bytes,
            label: 'VOID Meja ${order.tableNumber} (${p.name})',
          );
          routedStation = true;
        }
      }

      // Fallback: bila tidak ada kategori di-assign, kirim ke printer dapur
      // terpisah (non-checker & non-cashier) agar tidak menduplikasi kasir.
      if (!routedStation) {
        final kitchenFallback = saved
            .where((p) =>
                !p.hasRole(PrinterRole.checker) &&
                p.address != cashier.address)
            .toList();
        if (kitchenFallback.isNotEmpty) {
          final fb = kitchenFallback.first;
          final bytes =
              ReceiptBuilder(paperWidth: fb.paperCols).buildKitchenVoidTicket(
            orderId: order.id,
            tableNumber: order.tableNumber,
            productName: item.productName,
            qty: qty,
            voidedBy: voidedBy,
            voidedAt: voidedAt,
            printerLabel: fb.name.toUpperCase(),
            reason: reason,
            addons: item.addons,
            notes: item.notes,
          );
          await PrintQueueService.instance.enqueueForPrinter(
            fb,
            bytes: bytes,
            label: 'VOID Meja ${order.tableNumber} (${fb.name})',
          );
        }
      }
    } catch (e) {
      debugPrint('enqueueVoidItemPrints error: $e');
    }
  }

  Future<void> _enqueueVoidOrderPrint({
    required Order order,
    required List<OrderItem> items,
    required Map<String, double> paymentBreakdown,
    required String voidedBy,
    required String reason,
    required DateTime voidedAt,
    double crossShiftCashRefund = 0,
  }) async {
    try {
      final saved = await _printer.getSavedPrinters();
      if (saved.isEmpty) {
        debugPrint('enqueueVoidOrderPrint: tidak ada printer tersimpan.');
        return;
      }
      final outletName = await _safeOutletName();
      final cashier = _pickCashierPrinter(saved);
      final bytes =
          ReceiptBuilder(paperWidth: cashier.paperCols).buildVoidOrderSlip(
        outletName: outletName,
        orderId: order.id,
        tableNumber: order.tableNumber,
        totalAmount: order.totalAmount,
        items: items,
        paymentBreakdown: paymentBreakdown,
        voidedBy: voidedBy,
        voidedAt: voidedAt,
        reason: reason,
        crossShiftCashRefund: crossShiftCashRefund,
      );
      await PrintQueueService.instance.enqueueForPrinter(
        cashier,
        bytes: bytes,
        label: 'VOID TRANSAKSI Meja ${order.tableNumber}',
      );
    } catch (e) {
      debugPrint('enqueueVoidOrderPrint error: $e');
    }
  }

  Future<void> _enqueueTitipanPrint({
    required String action,
    required OrderItem item,
    required String sourceTable,
    required String targetTable,
    required String performedBy,
    required String reason,
    required DateTime performedAt,
  }) async {
    try {
      final saved = await _printer.getSavedPrinters();
      if (saved.isEmpty) {
        debugPrint('enqueueTitipanPrint: tidak ada printer tersimpan.');
        return;
      }
      final outletName = await _safeOutletName();
      final cashier = _pickCashierPrinter(saved);
      final titleTag = action == 'park' ? 'TITIP MEJA' : 'AMBIL TITIPAN';

      // 1. Bukti kasir SELALU dicetak.
      final cashierBytes =
          ReceiptBuilder(paperWidth: cashier.paperCols).buildTitipanSlip(
        outletName: outletName,
        action: action,
        productName: item.productName,
        qty: item.qty,
        price: item.price,
        sourceTable: sourceTable,
        targetTable: targetTable,
        performedBy: performedBy,
        performedAt: performedAt,
        reason: reason,
        addons: item.addons,
        notes: item.notes,
      );
      await PrintQueueService.instance.enqueueForPrinter(
        cashier,
        bytes: cashierBytes,
        label: '$titleTag: ${item.productName}',
      );

      // 2. Checker (opsional sesuai Pengaturan Cetakan).
      final options = await PrintOptionsService.instance.load();
      if (!options.printTitipanToChecker) return;
      for (final p in saved) {
        if (!p.hasRole(PrinterRole.checker)) continue;
        if (p.address == cashier.address) continue;
        final bytes =
            ReceiptBuilder(paperWidth: p.paperCols).buildTitipanSlip(
          outletName: outletName,
          action: action,
          productName: item.productName,
          qty: item.qty,
          price: item.price,
          sourceTable: sourceTable,
          targetTable: targetTable,
          performedBy: performedBy,
          performedAt: performedAt,
          reason: reason,
          addons: item.addons,
          notes: item.notes,
          printerLabel: 'CHECKER',
        );
        await PrintQueueService.instance.enqueueForPrinter(
          p,
          bytes: bytes,
          label: '$titleTag (CHECKER): ${item.productName}',
        );
      }
    } catch (e) {
      debugPrint('enqueueTitipanPrint error: $e');
    }
  }

  Future<void> enqueueKitchenPrints({
    required Order order,
    required List<OrderItem> items,
    required bool isAdditional,
    String waiterName = '',
  }) async {
    try {
      if (items.isEmpty) return;
      final printers = await _printer.getSavedPrinters();
      if (printers.isEmpty) {
        debugPrint('enqueueKitchenPrints: tidak ada printer tersimpan.');
        return;
      }

      final now = DateTime.now();
      var routedStation = false; // ada printer kategori yang kebagian item?

      // Rangkap tiket dapur/bar/checker sesuai printer.copies (Pengaturan).
      // Salinan ke-2..N dibangun dengan isCopy=true → bertanda "COPY".
      Future<void> enqueueCopies(PrinterDevice pr,
          List<int> Function(bool isCopy) build, String label) async {
        for (var c = 1; c <= pr.copies; c++) {
          await PrintQueueService.instance.enqueueForPrinter(
            pr,
            bytes: build(c > 1),
            label: c == 1 ? label : '$label (Copy $c)',
          );
        }
      }

      // Pemesan: nama waiter bila ada, jika tidak kasir pembuat order.
      final placedBy = waiterName.isNotEmpty
          ? waiterName
          : ((order.createdBy?.isNotEmpty ?? false)
              ? order.createdBy!
              : 'Kasir');

      // Peta id→nama kategori untuk tag di tiket checker (dimuat sekali).
      final hasChecker = printers.any((p) => p.hasRole(PrinterRole.checker));
      final categoryNames = <String, String>{};
      if (hasChecker) {
        final cats = await _db.query('categories', columns: ['id', 'name']);
        for (final c in cats) {
          categoryNames[c['id'] as String] = c['name'] as String? ?? '';
        }
      }

      for (final p in printers) {
        final builder = ReceiptBuilder(paperWidth: p.paperCols);
        if (p.hasRole(PrinterRole.checker)) {
          // Checker: tiket ekspeditor, SELALU 1 lembar (tak ikut rangkap —
          // fungsinya merakit pesanan, bukan tiket kerja per-stasiun).
          final bytes = builder.buildCheckerOrder(
            orderId: order.id,
            tableNumber: order.tableNumber,
            waiterName: waiterName,
            items: items,
            dateTime: now,
            categoryNames: categoryNames,
            isAdditional: isAdditional,
            customerName: order.customerName,
            pax: order.pax,
          );
          await PrintQueueService.instance.enqueueForPrinter(
            p,
            bytes: bytes,
            label: 'Meja ${order.tableNumber} (CHECKER)',
          );
          continue;
        }

        // Printer stasiun: hanya item dari kategori yang dipilihnya.
        final mine =
            items.where((it) => p.printsCategory(it.categoryId)).toList();
        if (mine.isEmpty) continue;
        await enqueueCopies(
          p,
          (isCopy) => builder.buildKitchenOrder(
            orderId: order.id,
            tableNumber: order.tableNumber,
            waiterName: waiterName,
            items: mine,
            dateTime: now,
            printerLabel: p.name.toUpperCase(),
            isAdditional: isAdditional,
            placedBy: placedBy,
            customerName: order.customerName,
            pax: order.pax,
            isCopy: isCopy,
          ),
          'Meja ${order.tableNumber} (${p.name})',
        );
        routedStation = true;
      }

      // Fallback: tak ada printer kategori yang cocok (kategori belum di-assign).
      // Cetak semua item ke printer non-checker pertama agar tiket tak hilang.
      if (!routedStation) {
        final fb = printers.firstWhere(
          (p) => !p.hasRole(PrinterRole.checker),
          orElse: () => printers.first,
        );
        if (!fb.hasRole(PrinterRole.checker)) {
          final builder = ReceiptBuilder(paperWidth: fb.paperCols);
          await enqueueCopies(
            fb,
            (isCopy) => builder.buildKitchenOrder(
              orderId: order.id,
              tableNumber: order.tableNumber,
              waiterName: waiterName,
              items: items,
              dateTime: now,
              printerLabel: fb.name.toUpperCase(),
              isAdditional: isAdditional,
              placedBy: placedBy,
              customerName: order.customerName,
              pax: order.pax,
              isCopy: isCopy,
            ),
            'Meja ${order.tableNumber}',
          );
          debugPrint(
              'enqueueKitchenPrints: belum ada kategori yang di-assign — semua item dikirim ke "${fb.name}". Atur kategori printer di Pengaturan untuk routing tepat.');
        }
      }
    } catch (e) {
      // Order sudah tersimpan; kegagalan enqueue tidak boleh membatalkan order.
      debugPrint('enqueueKitchenPrints error: $e');
    }
  }

  /// Tentukan tujuan cetak item ('kitchen' | 'bar') dari tujuan cetak kategori.
  /// Penanda tunggal: categories.print_destination (default 'kitchen').
  Future<String> _determineDestination(Product product) async {
    if (product.categoryId == null) return 'kitchen';
    final cats = await _db.query('categories',
        columns: ['print_destination'],
        where: 'id = ?',
        whereArgs: [product.categoryId],
        limit: 1);
    if (cats.isEmpty) return 'kitchen';
    return (cats.first['print_destination'] as String?) == 'bar'
        ? 'bar'
        : 'kitchen';
  }

  /// Subtotal berubah (tambah item / ubah qty): buang charge otomatis lama lalu
  /// terapkan ulang atas subtotal terkini + recalc total. Diskon/Kompliment
  /// manual (charge_id NULL) dipertahankan.
  Future<void> _reapplyAutoChargesAndRecalc(String orderId) async {
    await _db.delete('order_additional_charges',
        where: 'order_id = ? AND charge_id IS NOT NULL', whereArgs: [orderId]);
    await _applyAutoCharges(orderId);
  }

  Future<void> _applyAutoCharges(String orderId) async {
    final db = await _db.database;
    final now = DateTime.now();

    // Get active charges
    final charges = await _db.query(
      'additional_charges',
      where: 'is_active = 1',
    );

    if (charges.isNotEmpty) {
      // Get subtotal
      final items = await getOrderItems(orderId);
      final subtotal = items.fold(0.0, (sum, item) => sum + item.subtotal);

      // Basis pajak/charge = subtotal SETELAH diskon manual (DPP sesuai PB1/
      // PPN F&B). Diskon disimpan sebagai charge negatif (charge_id NULL) yang
      // TIDAK dihapus saat auto-charge di-reapply, jadi selalu terbaca di sini.
      // Contoh: subtotal 200rb − diskon 200rb → basis 0 → pajak 0 → total 0.
      final existing = await getOrderCharges(orderId);
      final discountAbs = existing
          .where((c) => c.isManual && c.name == 'Diskon' && c.appliedAmount < 0)
          .fold(0.0, (s, c) => s + (-c.appliedAmount));
      // Rumusnya ada di ChargeMath agar bisa diuji berdampingan dengan
      // kembarannya di cloud (CalculateOrderTotal) — nominal QRIS pesanan
      // online harus sama persis dengan tagihan yang dihitung di sini.
      final netBase = ChargeMath.base(subtotal, discountAbs);

      for (final chargeMap in charges) {
        final charge = AdditionalCharge.fromMap(chargeMap);
        final applied =
            ChargeMath.applied(charge.chargeType, charge.value, netBase);

        await db.insert('order_additional_charges', {
          'order_id': orderId,
          'charge_id': charge.id,
          'name': charge.name,
          'charge_type': charge.chargeType,
          'value': charge.value,
          'applied_amount': applied,
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        });
      }
    }

    // SELALU hitung ulang total + basket_size (penting untuk merge tanpa charge).
    await _recalculateOrderTotal(orderId);
  }

  Future<void> _recalculateOrderTotal(String orderId) async {
    final db = await _db.database;
    final now = DateTime.now();

    // Subtotal from items
    final items = await getOrderItems(orderId);
    final subtotal = items.fold(0.0, (sum, item) => sum + item.subtotal);

    // Sum charges
    final charges = await getOrderCharges(orderId);
    final chargesTotal = charges.fold(0.0, (sum, c) => sum + c.appliedAmount);

    double totalAmount = subtotal + chargesTotal;
    if (totalAmount < 0) totalAmount = 0;

    await db.update(
      'orders',
      {
        'total_amount': totalAmount,
        'basket_size': items.length,
        'updated_at': now.toIso8601String(),
      },
      where: 'id = ?',
      whereArgs: [orderId],
    );
  }

  Future<CashierShift?> _getActiveShift() async {
    final results = await _db.query(
      'cashier_shifts',
      where: "status = 'open'",
      orderBy: 'opened_at DESC',
      limit: 1,
    );
    if (results.isEmpty) return null;
    return CashierShift.fromMap(results.first);
  }
}

// ==================== INPUT DTOs ====================

class OrderItemInput {
  final String productId;
  final int qty;
  final String? notes;

  /// Add-on yang dipilih untuk baris ini. Harganya DILIPAT ke harga satuan item
  /// saat baris dibuat, sehingga subtotal, pajak, dan seluruh laporan tidak
  /// perlu tahu soal add-on sama sekali.
  final List<SelectedAddon> addons;

  const OrderItemInput({
    required this.productId,
    required this.qty,
    this.notes,
    this.addons = const [],
  });
}
