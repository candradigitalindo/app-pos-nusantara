import 'dart:async';

import 'package:flutter/foundation.dart' hide Category;

import '../models/models.dart';
import '../repositories/cashier_repository.dart';
import '../repositories/order_repository.dart';
import '../repositories/product_repository.dart';
import '../repositories/table_repository.dart';
import '../services/auth_service.dart';
import '../services/cash_drawer_service.dart';
import '../services/outlet_service.dart';
import '../services/print_queue_service.dart';
import '../services/printer_service.dart';
import '../services/procurement_payout_service.dart';
import '../services/receipt_builder.dart';

/// State untuk CashierScreen
class CashierState {
  final List<Category> categories;
  final List<Product> products;
  final List<RestaurantTable> tables;
  final Category? selectedCategory;
  final RestaurantTable? selectedTable;
  final Order? currentOrder;
  final List<OrderItem> orderItems;
  final List<OrderAdditionalCharge> orderCharges;
  final Map<String, int> cart;
  final Map<String, String> cartNotes;

  /// Add-on terpilih per produk di keranjang. Keranjang dikunci per produk,
  /// jadi satu produk membawa satu set add-on per sesi keranjang; untuk dua
  /// racikan berbeda dari menu yang sama, kirim yang pertama lalu tambahkan
  /// yang kedua ke order yang sama.
  final Map<String, List<SelectedAddon>> cartAddons;

  /// Jumlah add-on aktif per produk — dipakai grid menu untuk menandai menu
  /// mana yang membuka dialog pemilih saat ditekan.
  final Map<String, int> addonCounts;
  final Map<String, Product> productCache;
  final int pax; // jumlah tamu untuk order baru
  final String? customerName; // identitas customer (opsional)
  final String? customerPhone; // no HP customer (opsional)
  final bool isLoading;
  final bool isProcessing;
  final String? errorMessage;
  final Map<String, dynamic>? lastPaymentResult;
  final CashierShift? activeShift;

  const CashierState({
    this.categories = const [],
    this.products = const [],
    this.tables = const [],
    this.selectedCategory,
    this.selectedTable,
    this.currentOrder,
    this.orderItems = const [],
    this.orderCharges = const [],
    this.cart = const {},
    this.cartNotes = const {},
    this.cartAddons = const {},
    this.addonCounts = const {},
    this.productCache = const {},
    this.pax = 1,
    this.customerName,
    this.customerPhone,
    this.isLoading = false,
    this.isProcessing = false,
    this.errorMessage,
    this.lastPaymentResult,
    this.activeShift,
  });

  double get cartTotal => cart.entries.fold(0.0, (sum, e) {
        final p = productCache[e.key];
        final addons = SelectedAddon.totalOf(cartAddons[e.key] ?? const []);
        return sum + ((p?.price ?? 0) + addons) * e.value;
      });

  int get cartItemCount => cart.values.fold(0, (sum, qty) => sum + qty);

  /// Subtotal item order aktif (sebelum charge/diskon).
  double get orderSubtotal => orderItems.fold(0.0, (s, i) => s + i.subtotal);

  CashierState copyWith({
    List<Category>? categories,
    List<Product>? products,
    List<RestaurantTable>? tables,
    Category? selectedCategory,
    bool clearSelectedCategory = false,
    RestaurantTable? selectedTable,
    bool clearSelectedTable = false,
    Order? currentOrder,
    bool clearCurrentOrder = false,
    List<OrderItem>? orderItems,
    List<OrderAdditionalCharge>? orderCharges,
    Map<String, int>? cart,
    Map<String, String>? cartNotes,
    Map<String, List<SelectedAddon>>? cartAddons,
    Map<String, int>? addonCounts,
    Map<String, Product>? productCache,
    int? pax,
    String? customerName,
    String? customerPhone,
    bool clearCustomer = false,
    bool? isLoading,
    bool? isProcessing,
    String? errorMessage,
    bool clearError = false,
    Map<String, dynamic>? lastPaymentResult,
    bool clearPaymentResult = false,
    CashierShift? activeShift,
    bool clearActiveShift = false,
  }) {
    return CashierState(
      categories: categories ?? this.categories,
      products: products ?? this.products,
      tables: tables ?? this.tables,
      selectedCategory: clearSelectedCategory
          ? null
          : (selectedCategory ?? this.selectedCategory),
      selectedTable:
          clearSelectedTable ? null : (selectedTable ?? this.selectedTable),
      currentOrder:
          clearCurrentOrder ? null : (currentOrder ?? this.currentOrder),
      orderItems: orderItems ?? this.orderItems,
      orderCharges: orderCharges ?? this.orderCharges,
      cart: cart ?? this.cart,
      cartNotes: cartNotes ?? this.cartNotes,
      cartAddons: cartAddons ?? this.cartAddons,
      addonCounts: addonCounts ?? this.addonCounts,
      productCache: productCache ?? this.productCache,
      pax: pax ?? this.pax,
      customerName: clearCustomer ? null : (customerName ?? this.customerName),
      customerPhone:
          clearCustomer ? null : (customerPhone ?? this.customerPhone),
      isLoading: isLoading ?? this.isLoading,
      isProcessing: isProcessing ?? this.isProcessing,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      lastPaymentResult: clearPaymentResult
          ? null
          : (lastPaymentResult ?? this.lastPaymentResult),
      activeShift: clearActiveShift ? null : (activeShift ?? this.activeShift),
    );
  }
}

/// Controller untuk CashierScreen - memisahkan logic dari UI
class CashierController extends ChangeNotifier {
  final OrderRepository _orderRepo;
  final ProductRepository _productRepo;
  final TableRepository _tableRepo;
  final CashierRepository _cashierRepo;
  final OutletService _outletService;
  final AuthService _authService;

  CashierState _state = const CashierState();
  CashierState get state => _state;

  CashierController({
    OrderRepository? orderRepo,
    ProductRepository? productRepo,
    TableRepository? tableRepo,
    CashierRepository? cashierRepo,
    OutletService? outletService,
    AuthService? authService,
  })  : _orderRepo = orderRepo ?? OrderRepository(),
        _productRepo = productRepo ?? ProductRepository(),
        _tableRepo = tableRepo ?? TableRepository(),
        _cashierRepo = cashierRepo ?? CashierRepository(),
        _outletService = outletService ?? OutletService(),
        _authService = authService ?? AuthService();

  void _setState(CashierState newState) {
    _state = newState;
    notifyListeners();
  }

  // ── Data Loading ──────────────────────────────────────────────────────────

  Future<void> refreshProductPhotos() async {
    try {
      final latest = await _productRepo.getProducts();
      final urls = {for (final product in latest) product.id: product.photoUrl};
      _setState(_state.copyWith(
        products: _state.products
            .map((p) => p.withPhotoUrl(urls[p.id] ?? ''))
            .toList(),
        productCache: _state.productCache
            .map((id, p) => MapEntry(id, p.withPhotoUrl(urls[id] ?? ''))),
      ));
    } catch (_) {}
  }

  Future<void> loadData() async {
    _setState(_state.copyWith(isLoading: true, clearError: true));
    try {
      final results = await Future.wait([
        _productRepo.getCategories(),
        _tableRepo.getTables(),
        _cashierRepo.getActiveShift(),
        _productRepo.addonCountByProduct(),
      ]);
      final categories = results[0] as List<Category>;
      final tables = results[1] as List<RestaurantTable>;
      final shift = results[2] as CashierShift?;
      final addonCounts = results[3] as Map<String, int>;

      // Default "Semua" (selectedCategory == null) → tampilkan SEMUA item saat
      // pertama buka. Kategori tersimpan bila pengguna memilihnya.
      final selectedCategory = _state.selectedCategory;
      final products = selectedCategory != null
          ? await _productRepo.getProducts(categoryId: selectedCategory.id)
          : await _productRepo.getProducts();

      final productCache = Map<String, Product>.from(_state.productCache);
      for (final p in products) {
        productCache[p.id] = p;
      }

      _setState(_state.copyWith(
        categories: categories,
        tables: tables,
        products: products,
        selectedCategory: selectedCategory,
        productCache: productCache,
        addonCounts: addonCounts,
        activeShift: shift,
        clearActiveShift: shift == null,
        isLoading: false,
      ));
    } catch (e) {
      _setState(_state.copyWith(
        isLoading: false,
        errorMessage: 'Gagal memuat data: $e',
      ));
    }
  }

  /// Segarkan data yang bisa berubah dari perangkat/layar LAIN (station
  /// memesan, waiter menambah item, order dibayar) TANPA mengganggu keranjang
  /// yang sedang disusun kasir: hanya daftar meja, status shift, dan isi order
  /// yang sedang dibuka yang dimuat ulang.
  Future<void> refreshExternal() async {
    try {
      final tables = await _tableRepo.getTables();
      final shift = await _cashierRepo.getActiveShift();
      _setState(_state.copyWith(
        tables: tables,
        activeShift: shift,
        clearActiveShift: shift == null,
      ));

      final orderId = _state.currentOrder?.id;
      if (orderId == null) return;
      final order = await _orderRepo.getOrderById(orderId);
      if (order == null || order.isPaid) {
        // Order sudah dibayar/void dari perangkat lain → kosongkan panel.
        _setState(_state.copyWith(
          clearCurrentOrder: true,
          clearSelectedTable: true,
          orderItems: [],
          orderCharges: [],
        ));
        return;
      }
      await _loadOrderItems(orderId);
    } catch (_) {
      // Diamkan: ini penyegaran latar belakang, bukan aksi pengguna.
    }
  }

  Future<void> selectCategory(Category? cat) async {
    if (_state.isLoading) return; // ignore rapid taps while loading
    _setState(_state.copyWith(
      selectedCategory: cat,
      clearSelectedCategory: cat == null,
      isLoading: true,
    ));
    try {
      final products = await _productRepo.getProducts(categoryId: cat?.id);
      final productCache = Map<String, Product>.from(_state.productCache);
      for (final p in products) {
        productCache[p.id] = p;
      }
      _setState(_state.copyWith(
        products: products,
        productCache: productCache,
        isLoading: false,
      ));
    } catch (e) {
      _setState(_state.copyWith(
        isLoading: false,
        errorMessage: 'Gagal memuat produk: $e',
      ));
    }
  }

  // ── Shift Management ──────────────────────────────────────────────────────

  Future<List<User>> getCashierUsers() => _cashierRepo.getCashierUsers();

  Future<List<CashMovement>> getShiftMovements({String? shiftId}) async {
    final id = shiftId ?? _state.activeShift?.id;
    if (id == null) return [];
    return _cashierRepo.getShiftMovements(id);
  }

  Future<void> addCashMovement({
    required String type, // 'in' atau 'out'
    required String name,
    required double amount,
    String note = '',
  }) async {
    final shift = _state.activeShift;
    if (shift == null) return;
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _cashierRepo.addCashMovement(
        shiftId: shift.id,
        movementType: type,
        amount: amount,
        counterpartName: name,
        note: note,
      );
      _setState(_state.copyWith(isProcessing: false));
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal menyimpan: $e',
      ));
    }
  }

  Future<Map<String, double>> getShiftTotals({String? shiftId}) async {
    final id = shiftId ?? _state.activeShift?.id;
    if (id == null) return {};
    return _cashierRepo.getShiftTotals(id);
  }

  /// Laporan shift lengkap (termasuk metrik diskon/kompliment/void) untuk
  /// ditampilkan di dialog tutup kasir / ganti shift.
  Future<Map<String, dynamic>> getShiftReport({String? shiftId}) async {
    final id = shiftId ?? _state.activeShift?.id;
    if (id == null) return {};
    return _cashierRepo.getShiftReport(id);
  }

  Future<void> openShift({
    required double openingCash,
  }) async {
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _cashierRepo.openShift(
        openedBy: await _currentCashierName(), // akun yang sedang login
        openingCash: openingCash,
      );
      _setState(_state.copyWith(isProcessing: false));
      await loadData();
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal membuka shift: $e',
      ));
    }
  }

  /// Meja yang tagihannya belum lunas — syarat tutup kasir.
  Future<List<String>> unpaidTables() => _cashierRepo.unpaidTables();

  /// Returns an error for the dialog, or null only after the close commits.
  /// An explicit ID pins the operation to the shift the cashier reviewed.
  Future<String?> closeShift({String? shiftId}) async {
    final id = shiftId ?? _state.activeShift?.id;
    if (id == null) return 'Tidak ada shift aktif.';
    if (_state.isProcessing) return 'Proses lain masih berjalan. Coba lagi.';
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      final shift = await _cashierRepo.getActiveShift();
      if (shift == null || shift.id != id) {
        throw Exception('Shift sudah berubah. Tutup dialog lalu muat ulang.');
      }
      // Tutup dulu (set closed_at + kirim laporan ke cloud), BARU cetak — agar
      // angka struk == angka yang dikirim ke cloud (jendela [buka, closed_at)
      // yang sama). Kalau dibalik, cetak pakai jendela [buka, now) sedangkan
      // cloud pakai [buka, closed_at) → bisa beda bila ada transaksi di sela.
      // Cetak lewat antrian durable, jadi tetap tercetak walau printer sesaat off.
      final closed = await _cashierRepo.closeShift(
        shiftId: id,
        closedBy: await _currentCashierName(), // akun yang sedang login
      );
      // Closing has committed. Printing must never present it as failed or
      // leave this closed shift in the controller if the printer is offline.
      _setState(_state.copyWith(
        isProcessing: false,
        clearActiveShift: _state.activeShift?.id == id,
      ));
      await _printShiftReport(
        closed,
        title: 'TUTUP KASIR',
        closedAt: closed.closedAt,
      );
      return null;
    } catch (e) {
      final message = 'Gagal menutup shift: '
          '${e.toString().replaceFirst('Exception: ', '')}';
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: message,
      ));
      return message;
    }
  }

  Future<String?> swapShift({
    String? shiftId,
    required String handoverTo,
    required double newOpeningCash,
    String? notes,
  }) async {
    final id = shiftId ?? _state.activeShift?.id;
    if (id == null) return 'Tidak ada shift aktif.';
    if (_state.isProcessing) return 'Proses lain masih berjalan. Coba lagi.';
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      final shift = await _cashierRepo.getActiveShift();
      if (shift == null || shift.id != id) {
        throw Exception('Shift sudah berubah. Tutup dialog lalu muat ulang.');
      }
      // Tutup shift lama + buka shift baru terhubung (carry-over, handover_to,
      // previous_shift_id) lewat satu operasi; keduanya dikirim ke cloud.
      // Handover DULU (set closed_at + kirim laporan cloud), BARU cetak — agar
      // angka struk == angka yang dikirim ke cloud (jendela [buka, closed_at)
      // sama). Cetak lewat antrian durable, tetap tercetak walau printer off.
      final newShift = await _cashierRepo.handoverShift(
        currentShiftId: id,
        handoverToUserId: handoverTo,
        countedCash: newOpeningCash,
        notes: notes,
      );
      _setState(_state.copyWith(isProcessing: false, activeShift: newShift));
      await _printShiftReport(
        shift,
        title: 'GANTI SHIFT',
        // handoverTo = nama yang diketik/dipilih kasir (lihat _SwapShiftDialog),
        // dicetak apa adanya — BUKAN hasil resolusi id→nama (yang selalu gagal
        // karena tak ada id user di sini, sehingga baris "Serah ke" tak pernah
        // tercetak sebelumnya).
        handoverToName: handoverTo,
        countedCash: newOpeningCash,
        // newShift.openedAt == closed_at shift lama (di-set dari `now` yang
        // sama di handoverShift), jadi ini closed_at ASLI, bukan waktu cetak.
        closedAt: newShift.openedAt,
      );
      return null;
    } catch (e) {
      final message = 'Gagal mengganti shift: '
          '${e.toString().replaceFirst('Exception: ', '')}';
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: message,
      ));
      return message;
    }
  }

  // ── Cart Management ───────────────────────────────────────────────────────

  /// Tambah satu unit ke keranjang. [addons] hanya berlaku saat produk PERTAMA
  /// kali masuk keranjang — penambahan unit berikutnya mengikuti racikan yang
  /// sudah dipilih, supaya harga satu baris keranjang tidak ambigu.
  void addToCart(Product product, {List<SelectedAddon>? addons}) {
    final updated = Map<String, int>.from(_state.cart);
    final isNewLine = !updated.containsKey(product.id);
    updated[product.id] = (updated[product.id] ?? 0) + 1;
    final cache = Map<String, Product>.from(_state.productCache);
    cache[product.id] = product;

    Map<String, List<SelectedAddon>>? picks;
    if (isNewLine && addons != null && addons.isNotEmpty) {
      picks = Map<String, List<SelectedAddon>>.from(_state.cartAddons);
      picks[product.id] = addons;
    }

    _setState(_state.copyWith(
      cart: updated,
      productCache: cache,
      cartAddons: picks,
    ));
  }

  void removeFromCart(String productId) {
    final updated = Map<String, int>.from(_state.cart);
    if ((updated[productId] ?? 0) <= 1) {
      updated.remove(productId);
      final notes = Map<String, String>.from(_state.cartNotes)
        ..remove(productId);
      final picks = Map<String, List<SelectedAddon>>.from(_state.cartAddons)
        ..remove(productId);
      _setState(_state.copyWith(
        cart: updated,
        cartNotes: notes,
        cartAddons: picks,
      ));
    } else {
      updated[productId] = updated[productId]! - 1;
      _setState(_state.copyWith(cart: updated));
    }
  }

  /// Ganti racikan add-on satu baris keranjang (dari tombol edit di keranjang).
  void updateCartAddons(String productId, List<SelectedAddon> addons) {
    final picks = Map<String, List<SelectedAddon>>.from(_state.cartAddons);
    if (addons.isEmpty) {
      picks.remove(productId);
    } else {
      picks[productId] = addons;
    }
    _setState(_state.copyWith(cartAddons: picks));
  }

  /// Harga satuan baris keranjang = harga menu + seluruh add-on terpilih.
  double cartUnitPrice(Product product) =>
      product.price +
      SelectedAddon.totalOf(_state.cartAddons[product.id] ?? const []);

  /// Pilihan add-on yang tersedia untuk sebuah produk. Dipanggil hanya saat
  /// menu ditekan, jadi tidak membebani penggambaran grid.
  Future<List<ProductAddon>> addonsFor(String productId) =>
      _productRepo.getAddons(productId);

  void updateCartNote(String productId, String note) {
    final notes = Map<String, String>.from(_state.cartNotes);
    if (note.isEmpty) {
      notes.remove(productId);
    } else {
      notes[productId] = note;
    }
    _setState(_state.copyWith(cartNotes: notes));
  }

  /// Atur jumlah tamu (pax) untuk order baru (1..99).
  void setPax(int p) {
    _setState(_state.copyWith(pax: p.clamp(1, 99)));
  }

  /// Atur identitas customer (opsional) untuk order baru.
  void setCustomer({String? name, String? phone}) {
    _setState(_state.copyWith(
      customerName: name,
      customerPhone: phone,
      clearCustomer: name == null && phone == null,
    ));
  }

  void selectTable(RestaurantTable table) {
    _setState(_state.copyWith(
      selectedTable: table,
      orderItems: [],
      orderCharges: [],
      currentOrder: null,
      clearCurrentOrder: true,
      pax: 1, // reset pax untuk meja baru
      clearCustomer: true, // reset identitas customer
    ));
    if (table.status == 'occupied') {
      loadOrderForTable(table.tableNumber);
    }
  }

  void clearError() {
    _setState(_state.copyWith(clearError: true));
  }

  void clearPaymentResult() {
    _setState(_state.copyWith(clearPaymentResult: true));
  }

  // ── Order Operations ──────────────────────────────────────────────────────

  Future<bool> createOrder() async {
    if (_state.cart.isEmpty) return false;
    if (_state.isProcessing) return false; // cegah dobel order saat tap cepat

    // Jika sudah ada order aktif → tambah item ke order yang ada
    if (_state.currentOrder != null) {
      return _addToCurrentOrder();
    }

    if (_state.selectedTable == null) {
      _setState(_state.copyWith(errorMessage: 'Pilih meja terlebih dahulu'));
      return false;
    }

    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      final items = _state.cart.entries
          .map((e) => OrderItemInput(
                productId: e.key,
                qty: e.value,
                notes: _state.cartNotes[e.key],
                addons: _state.cartAddons[e.key] ?? const [],
              ))
          .toList();

      // Pemesan = akun yang sedang login; fallback ke pembuka shift, lalu 'Kasir'.
      final user = await _authService.currentUserFromSession();
      final orderedBy = (user?.fullName.isNotEmpty ?? false)
          ? user!.fullName
          : (user?.username ?? _state.activeShift?.openedBy ?? 'Kasir');

      final order = await _orderRepo.createOrder(
        tableNumber: _state.selectedTable!.tableNumber,
        items: items,
        pax: _state.pax,
        customerName: _state.customerName,
        customerPhone: _state.customerPhone,
        createdBy: orderedBy,
        waiterName:
            orderedBy, // catat pemesan di tiap item (untuk multi-pemesan)
      );

      await _loadOrderItems(order.id);

      _setState(_state.copyWith(
        cart: {},
        cartNotes: {},
        cartAddons: {},
        pax: 1, // reset untuk order berikutnya
        clearCustomer: true,
        isProcessing: false,
      ));
      return true;
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal membuat order: $e',
      ));
      return false;
    }
  }

  Future<bool> _addToCurrentOrder() async {
    final orderId = _state.currentOrder!.id;
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      final items = _state.cart.entries
          .map((e) => OrderItemInput(
                productId: e.key,
                qty: e.value,
                notes: _state.cartNotes[e.key],
                addons: _state.cartAddons[e.key] ?? const [],
              ))
          .toList();

      // Catat SIAPA yang menambah item ini (bisa beda dari pembuat order awal).
      final adder = await _currentCashierName();
      await _orderRepo.addItemToOrder(
          orderId: orderId, items: items, waiterName: adder);
      await _loadOrderItems(orderId);

      _setState(_state.copyWith(
        cart: {},
        cartNotes: {},
        cartAddons: {},
        isProcessing: false,
      ));
      return true;
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal menambah item: $e',
      ));
      return false;
    }
  }

  Future<void> _loadOrderItems(String orderId) async {
    final results = await Future.wait([
      _orderRepo.getOrderItems(orderId),
      _orderRepo.getOrderById(orderId),
      _orderRepo.getOrderCharges(orderId),
    ]);
    final items = results[0] as List<OrderItem>;
    final order = results[1] as Order?;
    final charges = results[2] as List<OrderAdditionalCharge>;
    _setState(_state.copyWith(
      orderItems: items,
      orderCharges: charges,
      currentOrder: order ?? _state.currentOrder,
    ));
  }

  Future<bool> processPayment(String method, double paidAmount) async {
    if (_state.currentOrder == null) return false;
    if (_state.isProcessing) return false; // cegah double-submit

    _setState(_state.copyWith(isProcessing: true, clearError: true));
    final orderSnapshot = _state.currentOrder!;
    final orderItemsSnapshot = List<OrderItem>.from(_state.orderItems);

    try {
      final result = await _orderRepo.processPayment(
        orderId: orderSnapshot.id,
        paymentMethod: method,
        paidAmount: paidAmount,
        createdBy: await _currentCashierName(), // catat pemroses pembayaran
      );

      final charges = await _orderRepo.getOrderCharges(orderSnapshot.id);

      // Print receipt in background (non-blocking)
      _printReceiptBackground(
          result, orderSnapshot, orderItemsSnapshot, charges);

      // Laci kasir: buka otomatis setelah lunas (ikut Pengaturan Printer).
      unawaited(
          CashDrawerService.instance.openAfterPayment(paymentMethod: method));

      _setState(_state.copyWith(
        currentOrder: null,
        clearCurrentOrder: true,
        orderItems: [],
        orderCharges: [],
        clearSelectedTable: true,
        isProcessing: false,
        lastPaymentResult: result,
      ));

      // Reload data to refresh table statuses
      await loadData();
      return true;
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal memproses pembayaran: $e',
      ));
      return false;
    }
  }

  /// Hitung porsi tagihan (termasuk pajak proporsional) untuk sejumlah UNIT
  /// terpilih per item. [qtyByItem] = {itemId: jumlah unit dipilih}.
  /// Mis. item "5x Nasi" bisa dipilih 2 unit saja.
  double splitShareForQty(Map<String, int> qtyByItem) {
    final order = _state.currentOrder;
    if (order == null) return 0;
    final items = _state.orderItems;
    final subtotal = items.fold<double>(0, (s, i) => s + i.subtotal);
    if (subtotal <= 0) return 0;
    double sel = 0;
    for (final i in items) {
      final q = qtyByItem[i.id] ?? 0;
      if (q > 0) sel += q * i.price;
    }
    return (sel / subtotal * order.totalAmount).roundToDouble();
  }

  /// Bayar SPLIT BILL untuk unit terpilih per item. [isFinal] = bagian terakhir
  /// → bayar sisa persis (hindari sisa receh pembulatan). Mengembalikan map
  /// hasil (status pembayaran) atau null bila gagal.
  Future<Map<String, dynamic>?> paySplitByQty({
    required Map<String, int> qtyByItem,
    required String method,
    required bool isFinal,
  }) async {
    final order = _state.currentOrder;
    if (order == null) return null;
    final amount = isFinal ? order.remaining : splitShareForQty(qtyByItem);
    return payPartial(amount: amount, method: method);
  }

  /// Bayar SEBAGIAN tagihan dengan satu metode. Dipakai untuk gabung pembayaran
  /// (mis. sebagian cash, sisanya QRIS) dan split per item. Order selesai +
  /// cetak struk saat total tercukupi.
  Future<Map<String, dynamic>?> payPartial({
    required double amount,
    required String method,
  }) async {
    final order = _state.currentOrder;
    if (order == null) return null;
    if (_state.isProcessing) return null;

    _setState(_state.copyWith(isProcessing: true, clearError: true));
    final orderSnapshot = order;
    final itemsSnapshot = List<OrderItem>.from(_state.orderItems);
    try {
      final result = await _orderRepo.splitBillPayment(
        orderId: order.id,
        amount: amount,
        paymentMethod: method,
        createdBy: await _currentCashierName(),
      );

      final paidOff = result['payment_status'] == 'paid';
      if (paidOff) {
        final charges = await _orderRepo.getOrderCharges(orderSnapshot.id);
        _printReceiptBackground(
          {
            'payment_method': method,
            'paid_amount': orderSnapshot.totalAmount,
            'change': 0.0,
            'total_amount': orderSnapshot.totalAmount,
          },
          orderSnapshot,
          itemsSnapshot,
          charges,
        );
        // Laci kasir: bagian terakhir split/gabung bayar → tagihan lunas.
        unawaited(
            CashDrawerService.instance.openAfterPayment(paymentMethod: method));
        _setState(_state.copyWith(
          currentOrder: null,
          clearCurrentOrder: true,
          orderItems: [],
          orderCharges: [],
          clearSelectedTable: true,
          isProcessing: false,
        ));
        await loadData();
      } else {
        await _loadOrderItems(order.id);
        _setState(_state.copyWith(isProcessing: false));
      }
      return result;
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage:
            'Gagal bayar: ${e.toString().replaceFirst('Exception: ', '')}',
      ));
      return null;
    }
  }

  // ── Pindah & Gabung Meja ──────────────────────────────────────────────────

  /// Pindahkan order aktif ke meja lain.
  Future<bool> moveOrderToTable(String newTableNumber) async {
    final order = _state.currentOrder;
    if (order == null) return false;
    if (_state.isProcessing) return false;
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _orderRepo.moveOrderToTable(
          orderId: order.id, newTableNumber: newTableNumber);
      _setState(_state.copyWith(isProcessing: false));
      await loadData();
      final moved = _state.tables
          .where((t) => t.tableNumber == newTableNumber)
          .firstOrNull;
      if (moved != null) selectTable(moved);
      return true;
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage:
            'Gagal pindah meja: ${e.toString().replaceFirst('Exception: ', '')}',
      ));
      return false;
    }
  }

  /// Order aktif di meja lain yang bisa digabung ke order saat ini.
  Future<List<Order>> getMergeableOrders() {
    final order = _state.currentOrder;
    if (order == null) return Future.value([]);
    return _orderRepo.getMergeableOrders(order.tableNumber);
  }

  /// Gabung order meja lain ([sourceOrderId]) ke order saat ini.
  Future<bool> mergeTable(String sourceOrderId) async {
    final order = _state.currentOrder;
    if (order == null) return false;
    if (_state.isProcessing) return false;
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _orderRepo.mergeOrders(
          targetOrderId: order.id, sourceOrderId: sourceOrderId);
      await _loadOrderItems(order.id); // refresh item + total gabungan
      _setState(_state.copyWith(isProcessing: false));
      await loadData(); // meja source kini available
      return true;
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage:
            'Gagal gabung meja: ${e.toString().replaceFirst('Exception: ', '')}',
      ));
      return false;
    }
  }

  /// Verifikasi otorisasi VOID. Diterima bila:
  /// 1. PIN cocok dengan PIN void bersama (pengaturan outlet), ATAU
  /// 2. PIN milik user ber-role berwenang (admin/manager/svp).
  Future<bool> verifyVoidPin(String pin) async =>
      (await _voidAuthorizer(pin)) != null;

  /// Nama pihak yang mengotorisasi aksi sensitif (void / titip / diskon /
  /// kompliment) dari [pin], atau null bila tidak berwenang.
  /// KEAMANAN: hanya menerima akun user aktif ber-role admin/manager/svp
  /// (fallback PIN bersama default '1234' dihapus agar kasir tidak bisa
  /// mengotorisasi sendiri tanpa jejak nama penanggung jawab).
  Future<String?> _voidAuthorizer(String pin) async {
    if (pin.trim().isEmpty) return null;
    try {
      final user = await _authService.loginByPin(pin.trim());
      if (AuthService.voidAuthorizedRoles.contains(user.role)) {
        return user.fullName.isNotEmpty ? user.fullName : user.username;
      }
    } catch (_) {}
    return null;
  }

  /// Nama otorisator KOMPLIMENT dari [pin] — aturan sama dengan void:
  /// PIN void bersama (pengaturan outlet) atau PIN user admin/manager/svp.
  /// null bila PIN salah / tidak berwenang.
  Future<String?> complimentAuthorizer(String pin) => _voidAuthorizer(pin);

  /// VOID (hapus) satu item order aktif. Butuh PIN manager/SVP (atau PIN void
  /// bersama). Mengembalikan 'ok' | 'invalid_pin' | 'error'.
  Future<String> voidOrderItem({
    required String itemId,
    required String pin,
    String reason = '',
    int? qty,
  }) async {
    final authorizer = await _voidAuthorizer(pin);
    if (authorizer == null) return 'invalid_pin';
    if (_state.isProcessing) return 'error';
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      final order = _state.currentOrder;
      await _orderRepo.voidOrderItem(
        itemId: itemId,
        voidedBy: authorizer,
        reason: reason.isEmpty ? 'Hapus item' : reason,
        qty: qty,
      );
      if (order != null) await _loadOrderItems(order.id);
      _setState(_state.copyWith(isProcessing: false));
      return 'ok';
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal hapus item: '
            '${e.toString().replaceFirst('Exception: ', '')}',
      ));
      return 'error';
    }
  }

  /// Order aktif di meja LAIN — tujuan "Pindah item" (reuse daftar gabung meja).
  Future<List<Order>> getMoveTargets() async {
    final cur = _state.currentOrder;
    if (cur == null) return [];
    return _orderRepo.getMergeableOrders(cur.tableNumber);
  }

  /// Pindahkan item terpilih ke order aktif [targetOrderId] (meja lain).
  /// Item dipindah tanpa memicu cetak dapur ulang. Bila order saat ini jadi
  /// kosong, keluar dari mode order. Return 'ok' | 'error'.
  Future<String> moveItemToTable({
    required String itemId,
    required String targetOrderId,
    int? qty,
  }) async {
    if (_state.isProcessing) return 'error';
    final order = _state.currentOrder;
    if (order == null) return 'error';
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _orderRepo.transferItemQty(
        itemId: itemId,
        qty: qty,
        targetOrderId: targetOrderId,
        movedBy: await _currentCashierName(),
      );
      final remaining = await _orderRepo.getOrderItems(order.id);
      if (remaining.isEmpty) {
        // Semua item pindah → order saat ini kosong, keluar dari mode order.
        _setState(_state.copyWith(
          currentOrder: null,
          clearCurrentOrder: true,
          orderItems: [],
          orderCharges: [],
          clearSelectedTable: true,
          isProcessing: false,
        ));
        await loadData();
      } else {
        await _loadOrderItems(order.id);
        _setState(_state.copyWith(isProcessing: false));
      }
      return 'ok';
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal pindah item: '
            '${e.toString().replaceFirst('Exception: ', '')}',
      ));
      return 'error';
    }
  }

  /// Titipkan satu item ke Meja Titipan (parked check) — wajib PIN Manager/SVP.
  /// Item dipindah tanpa cetak dapur ulang. Return 'ok' | 'invalid_pin' | 'error'.
  Future<String> parkItem(
      {required String itemId,
      required String pin,
      int? qty,
      String reason = ''}) async {
    final authorizer = await _voidAuthorizer(pin);
    if (authorizer == null) return 'invalid_pin';
    if (_state.isProcessing) return 'error';
    final order = _state.currentOrder;
    if (order == null) return 'error';
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _orderRepo.parkItem(
          itemId: itemId, qty: qty, movedBy: authorizer, reason: reason);
      final remaining = await _orderRepo.getOrderItems(order.id);
      if (remaining.isEmpty) {
        _setState(_state.copyWith(
          currentOrder: null,
          clearCurrentOrder: true,
          orderItems: [],
          orderCharges: [],
          clearSelectedTable: true,
          isProcessing: false,
        ));
        await loadData();
      } else {
        await _loadOrderItems(order.id);
        _setState(_state.copyWith(isProcessing: false));
      }
      return 'ok';
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal titip item: '
            '${e.toString().replaceFirst('Exception: ', '')}',
      ));
      return 'error';
    }
  }

  /// Daftar item yang sedang dititip (Meja Titipan).
  Future<List<OrderItem>> getHeldItems() => _orderRepo.getHeldItems();

  /// Void (waste) satu item titipan yang sudah tidak layak — wajib PIN
  /// Manager/SVP. Tercatat sebagai void item (auditable). Return
  /// 'ok' | 'invalid_pin' | 'error'.
  Future<String> voidHeldItem({
    required String itemId,
    required String pin,
    String reason = '',
    int? qty,
  }) async {
    final authorizer = await _voidAuthorizer(pin);
    if (authorizer == null) return 'invalid_pin';
    try {
      await _orderRepo.voidOrderItem(
        itemId: itemId,
        voidedBy: authorizer,
        reason: reason.isEmpty ? 'Titipan tidak terjual (waste)' : reason,
        qty: qty,
      );
      return 'ok';
    } catch (e) {
      return 'error';
    }
  }

  /// Tarik satu item titipan ke order tamu SAAT INI. Perlu ada order aktif.
  /// Return 'ok' | 'no_order' | 'error'.
  Future<String> pullHeldItem(String itemId, {int? qty}) async {
    if (_state.isProcessing) return 'error';
    final order = _state.currentOrder;
    if (order == null) return 'no_order';
    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _orderRepo.pullHeldItem(
        itemId: itemId,
        qty: qty,
        targetOrderId: order.id,
        movedBy: await _currentCashierName(),
      );
      await _loadOrderItems(order.id);
      _setState(_state.copyWith(isProcessing: false));
      return 'ok';
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal tarik titipan: '
            '${e.toString().replaceFirst('Exception: ', '')}',
      ));
      return 'error';
    }
  }

  /// Daftar order yang sudah di-void (Histori Void).
  Future<List<Order>> getVoidedOrders() => _orderRepo.getVoidedOrders();

  /// Transaksi sudah dibayar yang bisa di-void.
  Future<List<Order>> getRecentPaidOrders() => _orderRepo.getRecentPaidOrders();

  /// Void (batalkan) transaksi yang SUDAH dibayar. Butuh PIN manager valid.
  /// Alasan opsional. Mengembalikan 'ok' | 'invalid_pin' | 'error'.
  Future<String> voidPaidOrder({
    required String orderId,
    required String pin,
    String reason = '',
    String? voidedBy,
  }) async {
    final authorizer = await _voidAuthorizer(pin);
    if (authorizer == null) return 'invalid_pin';

    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _orderRepo.voidPaidOrder(
        orderId: orderId,
        voidedBy: voidedBy ?? authorizer,
        reason: reason.isEmpty ? 'Dibatalkan kasir' : reason,
      );
      _setState(_state.copyWith(isProcessing: false));
      await loadData();
      return 'ok';
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal void transaksi: $e',
      ));
      return 'error';
    }
  }

  /// Jadikan order saat ini sebagai kompliment (gratis). Mencatat siapa yang
  /// memberi kompliment & alasannya. Mengembalikan true bila berhasil.
  Future<bool> complimentCurrentOrder({
    required String complimentBy,
    String reason = '',
  }) async {
    final order = _state.currentOrder;
    if (order == null) return false;

    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _orderRepo.complimentOrder(
        orderId: order.id,
        complimentBy: complimentBy,
        reason: reason,
        createdBy: _state.activeShift?.openedBy ?? 'Kasir',
      );
      _setState(_state.copyWith(
        currentOrder: null,
        clearCurrentOrder: true,
        orderItems: [],
        orderCharges: [],
        clearSelectedTable: true,
        cart: {},
        cartNotes: {},
        cartAddons: {},
        isProcessing: false,
      ));
      await loadData();
      return true;
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage: 'Gagal kompliment: $e',
      ));
      return false;
    }
  }

  /// Terapkan diskon ke order saat ini (persentase/fixed). Mengembalikan
  /// true bila berhasil; pesan error tersimpan di state bila gagal.
  /// Terapkan diskon manual pada order aktif — WAJIB PIN Manager/SVP/Admin
  /// (menutup celah Tarik Titipan → Diskon 100% tanpa otorisasi).
  /// Mengembalikan 'ok' | 'invalid_pin' | 'error'.
  Future<String> applyDiscountToCurrentOrder({
    required String chargeType, // 'percentage' | 'fixed'
    required double value,
    required String pin,
    String note = '',
  }) async {
    final authorizer = await _voidAuthorizer(pin);
    if (authorizer == null) return 'invalid_pin';
    final order = _state.currentOrder;
    if (order == null) return 'error';

    final cleanNote = note.trim();
    final auditNote = cleanNote.isEmpty
        ? 'Otorisasi: $authorizer'
        : '[Otorisasi: $authorizer] $cleanNote';

    _setState(_state.copyWith(isProcessing: true, clearError: true));
    try {
      await _orderRepo.applyDiscount(
        orderId: order.id,
        chargeType: chargeType,
        value: value,
        note: auditNote,
      );
      await _loadOrderItems(order.id);
      _setState(_state.copyWith(isProcessing: false));
      return 'ok';
    } catch (e) {
      _setState(_state.copyWith(
        isProcessing: false,
        errorMessage:
            'Gagal menerapkan diskon: ${e.toString().replaceFirst('Exception: ', '')}',
      ));
      return 'error';
    }
  }

  void _printReceiptBackground(
    Map<String, dynamic> result,
    Order order,
    List<OrderItem> items,
    List<OrderAdditionalCharge> charges,
  ) {
    Future.microtask(() async {
      final data = await _paymentReceiptData(result, order, items, charges);
      await _printReceipt(data);
    });
  }

  /// Pilih printer kasir & cetak [data]. Aman dipanggil di background.
  Future<void> _printReceipt(ReceiptData data) async {
    try {
      final printerService = PrinterService();
      final saved = await printerService.getSavedPrinters();
      if (saved.isEmpty) {
        debugPrint('Cetak struk: tidak ada printer tersimpan.');
        return;
      }
      // Struk → printer ber-role 'cashier'. Fallback: printer yang BUKAN khusus
      // dapur/bar (checker), lalu printer pertama (setup 1 printer).
      final cashierPrinters =
          saved.where((p) => p.hasRole(PrinterRole.cashier)).toList();
      final printer = cashierPrinters.isNotEmpty
          ? cashierPrinters.first
          : saved.firstWhere(
              (p) => !p.hasRole(PrinterRole.checker),
              orElse: () => saved.first,
            );

      final builder = ReceiptBuilder(paperWidth: printer.paperCols);
      // Lewat ANTRIAN cetak (durable): retry otomatis + bila gagal tetap
      // tersimpan dan bisa "Cetak Ulang" dari layar Antrian Cetak.
      final label =
          '${data.isBill ? 'Tagihan' : 'Struk Bayar'} Meja ${data.tableNumber}';
      await PrintQueueService.instance.enqueueForPrinter(printer,
          bytes: builder.buildReceipt(data), label: label);
      // Rangkap: salinan ke-2..N ditandai "COPY" (printer.copies dari Pengaturan).
      for (var c = 2; c <= printer.copies; c++) {
        await PrintQueueService.instance.enqueueForPrinter(printer,
            bytes: builder.buildReceipt(data, isCopy: true),
            label: '$label (Copy)');
      }
    } catch (e) {
      debugPrint('Cetak struk error: $e');
    }
  }

  /// Cetak laporan TUTUP KASIR / GANTI SHIFT ke printer kasir.
  /// Dipanggil SETELAH shift ditutup/diganti. Isi laporan diambil dari
  /// snapshot yang dibekukan saat penutupan (identik dengan payload cloud),
  /// jadi cetak ulang kapan pun menghasilkan angka & daftar menu yang sama.
  /// Mengembalikan null bila sudah masuk antrean cetak, atau pesan kesalahan.
  Future<String?> _printShiftReport(
    CashierShift shift, {
    required String title,
    String? handoverToName,
    double? countedCash,
    DateTime? closedAt,
    bool reprint = false,
  }) async {
    try {
      final closing = await _cashierRepo.getClosingReport(shift.id);
      final report = closing.report;
      if (report.isEmpty) return 'Laporan shift tidak tersedia.';
      final movements = await _cashierRepo.getShiftMovements(shift.id);
      final outlet = await _outletService.loadOutlet();

      final printerService = PrinterService();
      final saved = await printerService.getSavedPrinters();
      if (saved.isEmpty) {
        debugPrint('Cetak laporan shift: tidak ada printer tersimpan.');
        return 'Belum ada printer tersimpan. Atur printer kasir di Pengaturan.';
      }
      // Printer ber-role 'cashier', fallback printer non-checker, lalu pertama.
      final cashierPrinters =
          saved.where((p) => p.hasRole(PrinterRole.cashier)).toList();
      final printer = cashierPrinters.isNotEmpty
          ? cashierPrinters.first
          : saved.firstWhere(
              (p) => !p.hasRole(PrinterRole.checker),
              orElse: () => saved.first,
            );

      final bytes =
          ReceiptBuilder(paperWidth: printer.paperCols).buildShiftReport(
        title: title,
        outletName: outlet.name.isNotEmpty ? outlet.name : 'POS Resto',
        shift: shift,
        report: report,
        movements: movements,
        closedAt: closedAt ?? DateTime.now(),
        handoverToName: handoverToName,
        countedCash: countedCash,
        reprintedAt: reprint ? DateTime.now() : null,
        recomputed: !closing.frozen,
      );
      // Lewat antrian cetak (durable + bisa cetak ulang bila gagal).
      await PrintQueueService.instance.enqueueForPrinter(printer,
          bytes: bytes, label: reprint ? '$title (cetak ulang)' : title);
      return null;
    } catch (e) {
      debugPrint('Cetak laporan shift error: $e');
      return 'Gagal mencetak laporan: '
          '${e.toString().replaceFirst('Exception: ', '')}';
    }
  }

  /// Shift yang sudah ditutup (terbaru dulu) untuk daftar cetak ulang.
  Future<
      List<
          ({
            CashierShift shift,
            double? salesTotal,
            int? salesCount,
            bool frozen
          })>> getRecentClosedShifts() => _cashierRepo.getRecentClosedShifts();

  /// Cetak ulang laporan TUTUP KASIR / GANTI SHIFT sebuah shift yang sudah
  /// ditutup. Isinya sama persis dengan cetakan pertama (snapshot penutupan),
  /// ditandai "CETAK ULANG" beserta waktu cetaknya.
  /// Mengembalikan null bila masuk antrean cetak, atau pesan kesalahan.
  Future<String?> reprintShiftReport(String shiftId) async {
    final shift = await _cashierRepo.getShiftById(shiftId);
    if (shift == null) return 'Shift tidak ditemukan.';
    if (shift.isOpen) return 'Shift ini belum ditutup.';
    final handover = (shift.handoverTo ?? '').trim();
    return _printShiftReport(
      shift,
      title: handover.isNotEmpty ? 'GANTI SHIFT' : 'TUTUP KASIR',
      handoverToName: handover.isNotEmpty ? handover : null,
      // Ganti shift: kas yang diserahkan = modal shift berikutnya (carry over).
      countedCash: handover.isNotEmpty ? shift.carryOverCash : null,
      closedAt: shift.closedAt,
      reprint: true,
    );
  }

  /// Otorisasi PIN manajer/SVP untuk uang keluar laci "Bayar Pengadaan".
  /// Mengembalikan nama pemberi izin, atau null bila PIN tidak berwenang.
  Future<String?> payoutAuthorizer(String pin) => _voidAuthorizer(pin);

  Future<String> currentCashierName() => _currentCashierName();

  /// Cetak Bukti Penyerahan Kas tugas "Bayar Pengadaan".
  /// Mengembalikan null bila masuk antrean cetak, atau pesan kesalahan.
  Future<String?> printProcurementPayoutProof(CashPayout p,
      {CashMovement? movement, bool reprint = false}) async {
    try {
      final outlet = await _outletService.loadOutlet();
      final saved = await PrinterService().getSavedPrinters();
      if (saved.isEmpty) {
        return 'Belum ada printer tersimpan. Atur printer kasir di Pengaturan.';
      }
      final cashierPrinters =
          saved.where((x) => x.hasRole(PrinterRole.cashier)).toList();
      final printer = cashierPrinters.isNotEmpty
          ? cashierPrinters.first
          : saved.firstWhere((x) => !x.hasRole(PrinterRole.checker),
              orElse: () => saved.first);
      final cashier = p.cashierName.isNotEmpty
          ? p.cashierName
          : await _currentCashierName();
      final bytes =
          ReceiptBuilder(paperWidth: printer.paperCols).buildCashPayoutProof(
        outletName: outlet.name.isNotEmpty ? outlet.name : 'POS Resto',
        requestNumber: p.requestNumber,
        vendorName: p.vendorName,
        itemsSummary: p.itemsSummary,
        recipient: p.recipientName,
        amount: p.amount,
        handedAt: movement?.createdAt ?? p.paidAt ?? p.claimedAt ?? DateTime.now(),
        cashierName: cashier,
        authorizedBy: p.authorizedBy,
        assignedBy: p.assignedBy,
        notes: p.notes,
        reprintedAt: reprint ? DateTime.now() : null,
      );
      await PrintQueueService.instance.enqueueForPrinter(printer,
          bytes: bytes,
          label: reprint
              ? 'BUKTI KAS ${p.requestNumber} (cetak ulang)'
              : 'BUKTI KAS ${p.requestNumber}');
      return null;
    } catch (e) {
      return 'Gagal mencetak bukti: ${e.toString().replaceFirst('Exception: ', '')}';
    }
  }

  String _ordererName(Order order) =>
      (order.createdBy?.isNotEmpty ?? false) ? order.createdBy! : 'Kasir';

  /// Daftar SEMUA pemesan (distinct) dari item — menangani kasus satu order
  /// punya item dari beberapa orang. Fallback ke pembuat order.
  String _orderersLabel(List<OrderItem> items, Order order) {
    final names = <String>{};
    for (final it in items) {
      final n = it.waiterName.trim();
      if (n.isNotEmpty) names.add(n);
    }
    if (names.isEmpty) return _ordererName(order);
    return names.join(', ');
  }

  /// Nama kasir yang SEDANG bertugas (pemroses pembayaran / pencetak) =
  /// akun yang sedang login. Fallback ke pembuka shift, lalu 'Kasir'.
  Future<String> _currentCashierName() async {
    final user = await _authService.currentUserFromSession();
    if (user != null) {
      return user.fullName.isNotEmpty ? user.fullName : user.username;
    }
    return _state.activeShift?.openedBy ?? 'Kasir';
  }

  Future<ReceiptData> _paymentReceiptData(
    Map<String, dynamic> result,
    Order order,
    List<OrderItem> items,
    List<OrderAdditionalCharge> charges,
  ) async {
    final o = await _outletService.loadOutlet();
    return ReceiptData.fromPaymentResult(
      result: result,
      order: order,
      orderItems: items,
      charges: charges,
      cashierName: await _currentCashierName(), // pemroses pembayaran
      ordererName: _orderersLabel(items, order), // semua pemesan
      outletName: o.name.isNotEmpty ? o.name : 'POS Resto',
      outletAddress: o.address,
      outletPhone: o.phone,
    );
  }

  /// Cetak TAGIHAN (bill) untuk order aktif — sebelum pembayaran.
  bool _printingDoc = false; // guard cetak tagihan/struk beruntun

  Future<bool> printCurrentBill() async {
    final order = _state.currentOrder;
    if (order == null) return false;
    if (_printingDoc) return false;
    _printingDoc = true;
    try {
      return await _doPrintCurrentBill(order);
    } finally {
      _printingDoc = false;
    }
  }

  Future<bool> _doPrintCurrentBill(Order order) async {
    final items = _state.orderItems;
    final charges = _state.orderCharges;
    final o = await _outletService.loadOutlet();
    final subtotal = items.fold<double>(0, (s, i) => s + i.subtotal);
    final data = ReceiptData(
      orderId: order.id,
      receiptNumber: 'BILL-${order.id.substring(0, 8).toUpperCase()}',
      tableNumber: order.tableNumber,
      customerName: order.customerName,
      cashierName: await _currentCashierName(), // petugas pencetak
      ordererName: _orderersLabel(items, order), // semua pemesan
      pax: order.pax,
      items: items
          .map((i) => ReceiptItem(
                name: i.productName,
                quantity: i.qty,
                price: i.price,
                total: i.subtotal,
                notes: i.notes.isNotEmpty ? i.notes : null,
                ordererName: i.waiterName,
              ))
          .toList(),
      subtotal: subtotal,
      charges: charges
          .map((c) => ReceiptCharge(name: c.name, amount: c.appliedAmount))
          .toList(),
      chargesTotal: charges.fold<double>(0, (s, c) => s + c.appliedAmount),
      total: order.totalAmount,
      dateTime: DateTime.now(),
      isBill: true,
      outletName: o.name.isNotEmpty ? o.name : 'POS Resto',
      outletAddress: o.address,
      outletPhone: o.phone,
    );
    await _printReceipt(data);
    return true;
  }

  /// Cetak ULANG struk pembayaran sebuah order yang sudah dibayar.
  Future<bool> reprintReceiptFor(Order order) async {
    if (_printingDoc) return false;
    _printingDoc = true;
    try {
      return await _doReprintReceiptFor(order);
    } finally {
      _printingDoc = false;
    }
  }

  Future<bool> _doReprintReceiptFor(Order order) async {
    final results = await Future.wait([
      _orderRepo.getOrderItems(order.id),
      _orderRepo.getOrderCharges(order.id),
      _orderRepo.getOrderPayments(order.id),
    ]);
    final items = results[0] as List<OrderItem>;
    final charges = results[1] as List<OrderAdditionalCharge>;
    final payments = results[2] as List<Payment>;

    final paid = payments.fold<double>(0, (s, p) => s + p.amount);
    final method = payments.isNotEmpty ? payments.first.paymentMethod : 'cash';
    final change =
        (paid - order.totalAmount) > 0 ? paid - order.totalAmount : 0.0;
    final o = await _outletService.loadOutlet();
    final subtotal = items.fold<double>(0, (s, i) => s + i.subtotal);

    final data = ReceiptData(
      orderId: order.id,
      receiptNumber: 'TRX-${order.id.substring(0, 8).toUpperCase()}',
      tableNumber: order.tableNumber,
      customerName: order.customerName,
      cashierName: await _currentCashierName(), // pemroses (cetak ulang)
      ordererName: _orderersLabel(items, order), // semua pemesan
      pax: order.pax,
      items: items
          .map((i) => ReceiptItem(
                name: i.productName,
                quantity: i.qty,
                price: i.price,
                total: i.subtotal,
                notes: i.notes.isNotEmpty ? i.notes : null,
                ordererName: i.waiterName,
              ))
          .toList(),
      subtotal: subtotal,
      charges: charges
          .map((c) => ReceiptCharge(name: c.name, amount: c.appliedAmount))
          .toList(),
      chargesTotal: charges.fold<double>(0, (s, c) => s + c.appliedAmount),
      total: order.totalAmount,
      paymentMethod: method,
      paidAmount: paid > 0 ? paid : order.totalAmount,
      changeAmount: change,
      dateTime: order.updatedAt,
      isBill: false,
      outletName: o.name.isNotEmpty ? o.name : 'POS Resto',
      outletAddress: o.address,
      outletPhone: o.phone,
      receiptFooter: 'Struk Ulang - Terima Kasih!',
    );
    await _printReceipt(data);
    return true;
  }

  // ── Auto-select table on open (from tables screen) ───────────────────────

  Future<void> initTable(String tableNumber) async {
    final table =
        _state.tables.where((t) => t.tableNumber == tableNumber).firstOrNull;
    if (table != null) selectTable(table);
    await loadOrderForTable(tableNumber);
  }

  // ── Load existing order for a table ──────────────────────────────────────

  Future<void> loadOrderForTable(String tableNumber) async {
    try {
      final order = await _orderRepo.getOrderByTable(tableNumber);
      if (order != null) {
        await _loadOrderItems(order.id);
      }
    } catch (e) {
      _setState(_state.copyWith(errorMessage: 'Gagal memuat order: $e'));
    }
  }
}
