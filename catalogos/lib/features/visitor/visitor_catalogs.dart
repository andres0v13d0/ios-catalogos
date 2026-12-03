import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/network/dio_provider.dart';
import '../../core/storage/storage.dart';
import '../auth/presentation/auth_state_provider.dart';
import '../buy/cart_controller.dart';
import 'catalog_access.dart';
import '../shared_catalogs/domain/catalog.dart';
import '../shared_catalogs/presentation/shared_catalogs_controller.dart';

/// Catálogo guardado por un visitante (sin cuenta). Vive solo en el celular.
class VisitorCatalog {
  const VisitorCatalog({
    required this.shortUuid,
    required this.catalogId,
    required this.name,
    this.logoUrl,
    this.providerName,
    this.bannerUrl,
    this.priceField,
    this.phone,
    this.isReseller = false,
    this.isFlystock = false,
    this.requiresCheckout = true,
  });

  /// Catálogo de un revendedor visto como público: no se muestra el proveedor.
  final bool isReseller;

  /// Catálogo del POS de Flystock (llega por el puente del backend): sin chat con
  /// proveedor y su pedido se ve en pos.flystock.com.co.
  final bool isFlystock;

  /// `false` = el catálogo solo arma el mensaje de WhatsApp, no crea pedido.
  final bool requiresCheckout;

  final String shortUuid;
  final String catalogId;
  final String name;
  final String? logoUrl;
  final String? providerName;
  final String? bannerUrl;
  final String? priceField;

  /// WhatsApp del catálogo (proveedor o, en un canal, revendedor): ahí se envía el pedido.
  final String? phone;

  /// Forma que entiende la tarjeta del carrusel (la misma de los catálogos compartidos).
  Catalog toCatalog() => Catalog(
    id: shortUuid,
    displayName: name,
    providerId: 0,
    providerName: providerName,
    providerLogoUrl: logoUrl,
    bannerUrl: bannerUrl,
    priceField: priceField,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'shortUuid': shortUuid,
    'catalogId': catalogId,
    'name': name,
    'logoUrl': logoUrl,
    'providerName': providerName,
    'bannerUrl': bannerUrl,
    'priceField': priceField,
    'phone': phone,
    'isReseller': isReseller,
    'isFlystock': isFlystock,
    'requiresCheckout': requiresCheckout,
  };

  factory VisitorCatalog.fromJson(Map<String, dynamic> j) => VisitorCatalog(
    shortUuid: j['shortUuid'] as String,
    catalogId: j['catalogId'] as String,
    name: j['name'] as String,
    logoUrl: j['logoUrl'] as String?,
    providerName: j['providerName'] as String?,
    bannerUrl: j['bannerUrl'] as String?,
    priceField: j['priceField'] as String?,
    phone: j['phone'] as String?,
    isReseller: j['isReseller'] as bool? ?? false,
    isFlystock: j['isFlystock'] as bool? ?? false,
    requiresCheckout: j['requiresCheckout'] as bool? ?? true,
  );
}

/// Tarjeta de producto para el chat (lo que espera `PRODUCT` en el backend).
Map<String, dynamic> productChatPayload(VisitorCatalog c, VisitorProduct p) =>
    <String, dynamic>{
      'productId': p.id,
      'name': p.name,
      if (p.priceFrom > 0) 'price': p.priceFrom,
      'currency': 'COP',
      'imageUrl': ?p.image,
      'shortUuid': c.shortUuid,
      'catalogId': c.catalogId,
    };

/// Producto de `POST /catalog/products/previews`. `prices` es cantidad→precio.
class VisitorProduct {
  const VisitorProduct({
    required this.id,
    required this.name,
    required this.prices,
    this.image,
    this.images = const <String>[],
    this.description,
    this.minTotal = 1,
    this.colors = const <String>[],
    this.sizes = const <String>[],
    this.isNew = false,
    this.colorPhoto = const <String, int>{},
  });

  final String id;
  final String name;

  /// Foto (posición en [images]) que el proveedor asoció a cada color; opcional.
  final Map<String, int> colorPhoto;

  /// Producto agregado hace poco (el backend lo lista en `newProductIds`).
  final bool isNew;

  VisitorProduct asNew() => VisitorProduct(
    id: id,
    name: name,
    prices: prices,
    image: image,
    images: images,
    description: description,
    minTotal: minTotal,
    colors: colors,
    sizes: sizes,
    isNew: true,
    colorPhoto: colorPhoto,
  );

  /// El mismo producto sin precios (cuando el proveedor no dio acceso).
  VisitorProduct withoutPrices() => VisitorProduct(
    id: id,
    name: name,
    prices: const <int, int>{},
    image: image,
    images: images,
    description: description,
    minTotal: minTotal,
    colors: colors,
    sizes: sizes,
    isNew: isNew,
    colorPhoto: colorPhoto,
  );

  /// Portada (primera imagen) para tarjetas y cuadrículas.
  final String? image;

  /// Todas las imágenes del producto, la portada primero (galería).
  final List<String> images;
  final String? description;
  final Map<int, int> prices;
  final int minTotal;
  final List<String> colors;
  final List<String> sizes;

  /// Cantidades que ofrece el proveedor: las claves del mapa de precios que
  /// alcanzan el mínimo. Sin precios, solo el mínimo.
  List<int> get quantityOptions {
    final List<int> o = prices.keys.where((int q) => q >= minTotal).toList()
      ..sort();
    return o.isEmpty ? <int>[minTotal] : o;
  }

  int get priceFrom {
    final Iterable<int> p = prices.values.where((int v) => v > 0);
    return p.isEmpty ? 0 : p.reduce((int a, int b) => a < b ? a : b);
  }

  /// Precio unitario: el del mayor umbral que no supere [qty].
  int priceFor(int qty) {
    final List<MapEntry<int, int>> e = prices.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    int chosen = e.isEmpty ? 0 : e.first.value;
    for (final MapEntry<int, int> x in e) {
      if (qty >= x.key) chosen = x.value;
    }
    return chosen;
  }

  factory VisitorProduct.fromJson(Map<String, dynamic> j) {
    String? image;
    final List<String> gallery = <String>[];
    final Map<String, int> indexByUrl =
        <String, int>{}; // imageUrl → posición en gallery
    for (final Object? i in (j['imagenes'] as List<dynamic>?) ?? const []) {
      final Map<String, dynamic>? m = (i as Map?)?.cast<String, dynamic>();
      final String? u = (m?['mediumUrl'] ?? m?['imageUrl']) as String?;
      final String? full = (m?['fullUrl'] ?? m?['imageUrl'] ?? u) as String?;
      if (u != null && u.isNotEmpty) image ??= u;
      if (full != null && full.isNotEmpty) {
        final String? orig = m?['imageUrl'] as String?;
        if (orig != null) indexByUrl[orig] = gallery.length;
        gallery.add(full);
      }
    }
    final Map<int, int> prices = <int, int>{};
    ((j['precios'] as Map?)?.cast<String, dynamic>() ?? const {}).forEach((
      String k,
      dynamic v,
    ) {
      final int? q = int.tryParse(k);
      final int p = v is num ? v.toInt() : int.tryParse('$v') ?? 0;
      if (q != null && q > 0 && p > 0) prices[q] = p;
    });
    List<String> strs(Object? o) => o is List
        ? o.map((e) => '$e'.trim()).where((s) => s.isNotEmpty).toSet().toList()
        : const <String>[];
    return VisitorProduct(
      id: j['id'] as String? ?? '',
      name: (j['nombre'] as String?)?.trim() ?? '',
      image: image,
      images: gallery,
      description: (j['descripcion'] as String?)?.trim(),
      prices: prices,
      minTotal: (j['minTotalProduct'] as num?)?.toInt() ?? 1,
      colors: strs(j['colores']),
      sizes: strs(j['tallas']),
      colorPhoto: <String, int>{
        for (final MapEntry<String, dynamic> e
            in ((j['coloresImagenes'] as Map?)?.cast<String, dynamic>() ??
                    const <String, dynamic>{})
                .entries)
          if (indexByUrl[e.value] != null) e.key: indexByUrl[e.value]!,
      },
    );
  }
}

/// Extrae el código corto (≥ 8 caracteres) de un enlace o código pegado.
/// Los enlaces `share.minymol.com` son redirects y se resuelven en [lookup].
String? parseCatalogCode(String raw) {
  final String input = raw.trim();
  if (input.isEmpty) return null;
  final Uri? uri = input.contains('/') || input.contains('.')
      ? Uri.tryParse(input.contains('://') ? input : 'https://$input')
      : null;
  final String last = uri == null
      ? input
      : uri.pathSegments.where((String s) => s.isNotEmpty).lastOrNull ?? '';
  final String code = last.replaceAll(RegExp(r'[^A-Za-z0-9-]'), '');
  return code.length >= 8 ? code : null;
}

/// Enlaces de "compartir" que hay que seguir (302) para sacar el código del catálogo:
/// `share.minymol.com/<id>` y `pos.flystock.com.co/share/<id>` (el id no es el código).
bool isShareRedirectLink(Uri uri) {
  final String host = uri.host.toLowerCase();
  if (host == 'share.minymol.com') return true;
  return host.endsWith('flystock.com.co') &&
      uri.pathSegments.where((String s) => s.isNotEmpty).firstOrNull == 'share';
}

/// Acceso a los endpoints públicos (no requieren sesión).
class VisitorCatalogApi {
  VisitorCatalogApi(this._dio, {bool Function(String id)? isReseller})
    : _isReseller = isReseller ?? ((_) => false);

  final Dio _dio;

  /// `true` si el id (catálogo o código) es un catálogo que un proveedor le
  /// compartió al revendedor: se lee con su sesión y a precio del proveedor.
  final bool Function(String id) _isReseller;

  /// Resuelve lo que pegó el usuario a un [VisitorCatalog]; `null` si no existe.
  Future<VisitorCatalog?> lookup(String raw) async =>
      (await lookupPage(raw))?.catalog;

  /// Igual que [lookup] pero con la página completa (cantidad de productos).
  Future<CatalogPage?> lookupPage(String raw) async {
    String? code = parseCatalogCode(raw);
    final Uri? uri = Uri.tryParse(
      raw.trim().contains('://') ? raw.trim() : 'https://${raw.trim()}',
    );
    if (uri != null && isShareRedirectLink(uri)) {
      final Response<dynamic> r = await _dio.get<dynamic>(
        uri.replace(query: '').toString(),
        options: Options(
          followRedirects: false,
          validateStatus: (int? s) => s != null && s < 500,
          headers: const <String, String>{
            'User-Agent':
                'Mozilla/5.0 (Linux; Android) AppleWebKit/537.36 Flimas/1.0',
          },
        ),
      );
      final String? loc = r.headers.value('location');
      code = loc == null ? null : parseCatalogCode(loc);
    }
    if (code == null) return null;
    try {
      return await fetchPage(code);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404) return null;
      rethrow;
    }
  }

  /// Búsqueda y filtro por categoría/subcategoría los resuelve el backend solo en
  /// `/catalog/short`; el de catálogos compartidos al revendedor los ignora.
  Future<CatalogPage> fetchPage(
    String shortUuid, {
    String? search,
    String? categoryId,
    String? subcategoryId,
  }) async {
    final bool shared = _isReseller(shortUuid);
    final Response<Map<String, dynamic>> r = await _dio
        .get<Map<String, dynamic>>(
          shared
              ? '/reseller/app/catalogs/$shortUuid/page'
              : '/catalog/short/$shortUuid',
          queryParameters: shared
              ? null
              : <String, String>{
                  if (search != null && search.trim().isNotEmpty)
                    'search': search.trim(),
                  'categoryId': ?categoryId,
                  'subcategoryId': ?subcategoryId,
                },
        );
    final Map<String, dynamic> d = r.data ?? const <String, dynamic>{};
    final Map<String, dynamic>? c = (d['catalog'] as Map?)
        ?.cast<String, dynamic>();
    String? first(List<Object?> v) => v
        .whereType<String>()
        .map((String s) => s.trim())
        .where((String s) => s.isNotEmpty)
        .firstOrNull;
    List<String> ids(Object? o) =>
        ((o as List<dynamic>?) ?? const []).whereType<String>().toList();
    return CatalogPage(
      catalog: VisitorCatalog(
        shortUuid: shortUuid,
        catalogId: c?['id'] as String? ?? shortUuid,
        name:
            first(<Object?>[
              c?['publicName'],
              c?['name'],
              d['nombre_empresa'],
            ]) ??
            'Catálogo',
        logoUrl: first(<Object?>[d['logo_optimized_url'], d['logo_url']]),
        providerName: first(<Object?>[d['nombre_empresa']]),
        bannerUrl: first(<Object?>[
          c?['banner_url'],
          c?['bannerUrl'],
          d['banner_url'],
        ]),
        priceField: c?['priceField'] as String?,
        phone: first(<Object?>[d['telefono'], c?['telefono']]),
        isReseller: !shared && c?['isReseller'] == true,
        isFlystock: d['isFlystock'] == true,
        requiresCheckout: d['requiresCheckout'] != false,
      ),
      newIds: ids(d['newProductIds']),
      ids: ids(d['productIds']),
      categories: _parseCategories(c?['categories']),
      subcategories: _chips(c?['subcategories']),
      minOrderUnits: (c?['minOrderUnits'] as num?)?.toInt(),
      minOrderAmount: (c?['minOrderAmount'] as num?)?.toInt(),
    );
  }

  /// `POST /catalog-orders` (público, App Check). Un pedido por catálogo.
  /// Reenviar con el mismo [clientOrderId] devuelve el mismo pedido.
  Future<SubmittedOrder> submitOrder({
    required String clientOrderId,
    required String shortUuid,
    required List<CartLine> lines,
    required BuyerInfo buyer,
    String? notes,
  }) async {
    String? clean(String? v) => v == null || v.trim().isEmpty ? null : v.trim();
    final Response<Map<String, dynamic>> r = await _dio
        .post<Map<String, dynamic>>(
          '/catalog-orders',
          data: <String, dynamic>{
            'clientOrderId': clientOrderId,
            'shortUuid': shortUuid,
            'source': 'flyplus',
            'buyer': <String, dynamic>{
              'nombre': ?clean(buyer.nombre),
              'celular': ?clean(buyer.celular),
              'ciudad': ?clean(buyer.ciudad),
              'direccion': ?clean(buyer.direccion),
            },
            'items': <Map<String, dynamic>>[
              for (final CartLine l in lines)
                <String, dynamic>{
                  'productId': l.productId,
                  'quantity': l.quantity,
                  'color': ?l.color,
                  'size': ?l.size,
                },
            ],
            'notes': ?clean(notes),
          },
        );
    final Map<String, dynamic> d = r.data ?? const <String, dynamic>{};
    return SubmittedOrder(
      orderId: d['orderId'] as String?,
      number: (d['providerOrderNumber'] as num?)?.toInt() ?? 0,
      total: (d['total'] as num?) ?? 0,
    );
  }

  /// Enlace compartible del pedido (título con el número, resumen y SIN imagen).
  /// Si el servidor no lo puede crear, se usa el enlace directo del pedido.
  Future<String> createOrderShare({
    required String title,
    required String description,
    required String redirectUrl,
  }) async {
    try {
      final Response<Map<String, dynamic>> r = await _dio
          .post<Map<String, dynamic>>(
            '/share',
            data: <String, dynamic>{
              'title': title,
              'description': description,
              'redirectUrl': redirectUrl,
            },
          );
      final Object? url = r.data?['shareUrl'];
      return url is String && url.isNotEmpty ? url : redirectUrl;
    } on DioException {
      return redirectUrl;
    }
  }

  /// Vista pública de un pedido (`GET /catalog-orders/public/:id`): estado
  /// actualizado y productos, sin datos de contacto.
  Future<PublicOrderView> publicOrder(String id) async {
    final Response<Map<String, dynamic>> r = await _dio
        .get<Map<String, dynamic>>('/catalog-orders/public/$id');
    return PublicOrderView.fromJson(r.data ?? const <String, dynamic>{});
  }

  /// Sube los catálogos guardados del celular a la cuenta y devuelve todos los
  /// de la cuenta (`POST /reseller/app/library/sync`; requiere sesión).
  /// shortcut: `addedAt` se deriva del orden local (más reciente primero)
  /// porque el celular no guarda la fecha; guardarla si el orden importa más.
  Future<List<({String shortUuid, String catalogId})>> syncLibrary(
    List<VisitorCatalog> local,
  ) async {
    final DateTime now = DateTime.now().toUtc();
    final Response<List<dynamic>> r = await _dio.post<List<dynamic>>(
      '/reseller/app/library/sync',
      data: <String, dynamic>{
        'catalogs': <Map<String, dynamic>>[
          for (final (int i, VisitorCatalog c) in local.indexed)
            <String, dynamic>{
              'shortUuid': c.shortUuid,
              'addedAt': now.subtract(Duration(minutes: i)).toIso8601String(),
            },
        ],
      },
    );
    return <({String shortUuid, String catalogId})>[
      for (final Map<dynamic, dynamic> e
          in (r.data ?? const <dynamic>[]).whereType<Map<dynamic, dynamic>>())
        (
          shortUuid: e['shortUuid'] as String? ?? '',
          catalogId: e['catalogId'] as String? ?? '',
        ),
    ].where((e) => e.catalogId.isNotEmpty).toList();
  }

  /// `true` si el proveedor dejó el catálogo público (precios sin iniciar sesión).
  Future<bool> isPublicCatalog(String catalogId) async {
    final Response<Map<String, dynamic>> r = await _dio
        .get<Map<String, dynamic>>('/catalog-access/$catalogId');
    return r.data?['mode'] == 'public';
  }

  /// Acceso de la cuenta al catálogo (`GET /reseller/app/library/access`).
  Future<CatalogAccess> accessFor(String catalogId) async {
    final Response<Map<String, dynamic>> r = await _dio
        .get<Map<String, dynamic>>(
          '/reseller/app/library/access',
          queryParameters: <String, dynamic>{'ids': catalogId},
        );
    return CatalogAccess.parse(r.data?[catalogId]);
  }

  /// Quita un catálogo de la biblioteca de la cuenta.
  Future<void> removeFromLibrary(String catalogId) async {
    await _dio.delete<dynamic>('/reseller/app/library/$catalogId');
  }

  /// `true` si [code] es el id de un catálogo que un proveedor le compartió al
  /// revendedor (no un enlace: los enlaces usan el código corto).
  bool isSharedCode(String code) => _isReseller(code);

  Future<List<VisitorProduct>> previews(
    List<String> ids,
    String catalogId, {
    bool shared = false,
  }) async {
    if (ids.isEmpty) return const <VisitorProduct>[];
    // Catálogo compartido por un proveedor: precio del proveedor (no el de venta).
    final Response<List<dynamic>> r = await _dio.post<List<dynamic>>(
      shared
          ? '/reseller/app/catalogs/$catalogId/previews'
          : '/catalog/products/previews',
      data: <String, dynamic>{'ids': ids, if (!shared) 'catalogId': catalogId},
    );
    return (r.data ?? const [])
        .whereType<Map<dynamic, dynamic>>()
        .map(
          (Map<dynamic, dynamic> e) =>
              VisitorProduct.fromJson(e.cast<String, dynamic>()),
        )
        .toList();
  }
}

/// Datos del comprador visitante. Solo el nombre es obligatorio.
class BuyerInfo {
  const BuyerInfo({this.nombre, this.celular, this.ciudad, this.direccion});

  final String? nombre;
  final String? celular;
  final String? ciudad;
  final String? direccion;
}

/// UUID v4 para la idempotencia del pedido (`clientOrderId`).
String newUuid() {
  final Random r = Random.secure();
  final List<int> b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  String h(int i) => b[i].toRadixString(16).padLeft(2, '0');
  return '${h(0)}${h(1)}${h(2)}${h(3)}-${h(4)}${h(5)}-${h(6)}${h(7)}-'
      '${h(8)}${h(9)}-${h(10)}${h(11)}${h(12)}${h(13)}${h(14)}${h(15)}';
}

/// Resultado de enviar un pedido (total calculado por el servidor).
class SubmittedOrder {
  const SubmittedOrder({
    this.orderId,
    required this.number,
    required this.total,
  });

  final String? orderId;
  final int number;
  final num total;
}

class PublicOrderItem {
  const PublicOrderItem({
    required this.name,
    required this.quantity,
    this.imageUrl,
    this.color,
    this.size,
    this.totalPrice,
    this.unitPrice,
  });

  final String name;
  final int quantity;
  final String? imageUrl;
  final String? color;
  final String? size;
  final num? totalPrice;
  final num? unitPrice;
}

/// Estado y contenido de un pedido tal como lo ve quien lo hizo.
class PublicOrderView {
  const PublicOrderView({
    required this.number,
    required this.status,
    required this.createdAt,
    this.catalogName,
    this.providerName,
    this.notes,
    this.total,
    this.items = const <PublicOrderItem>[],
  });

  final int number;
  final String status;
  final DateTime createdAt;
  final String? catalogName;
  final String? providerName;
  final String? notes;
  final num? total;
  final List<PublicOrderItem> items;

  /// Texto para el comprador (el pedido nuevo se ve como "Recibido").
  String get statusLabel => switch (status) {
    'confirmed' => 'Confirmado',
    'preparing' => 'En preparación',
    'delivered' => 'Entregado',
    'canceled' => 'Anulado',
    _ => 'Recibido',
  };

  factory PublicOrderView.fromJson(Map<String, dynamic> j) => PublicOrderView(
    number: (j['number'] as num?)?.toInt() ?? 0,
    status: '${j['status']}',
    createdAt:
        DateTime.tryParse('${j['createdAt']}')?.toLocal() ?? DateTime.now(),
    catalogName: j['catalogName'] as String?,
    providerName: j['providerName'] as String?,
    notes: j['notes'] as String?,
    total: j['total'] as num?,
    items: ((j['items'] as List?) ?? const <dynamic>[]).map((dynamic e) {
      final Map<String, dynamic> m = Map<String, dynamic>.from(e as Map);
      return PublicOrderItem(
        name: '${m['productName']}',
        quantity: (m['quantity'] as num?)?.toInt() ?? 0,
        imageUrl: m['imageUrl'] as String?,
        color: m['color'] as String?,
        size: m['size'] as String?,
        totalPrice: m['totalPrice'] as num?,
        unitPrice: m['unitPrice'] as num?,
      );
    }).toList(),
  );
}

class CatalogChip {
  const CatalogChip(this.id, this.name);

  final String id;
  final String name;
}

class CatalogCategory extends CatalogChip {
  const CatalogCategory(super.id, super.name, this.subs);

  final List<CatalogChip> subs;
}

List<Map<String, dynamic>> _maps(Object? o) =>
    ((o as List?) ?? const <dynamic>[])
        .whereType<Map<dynamic, dynamic>>()
        .map((Map<dynamic, dynamic> m) => m.cast<String, dynamic>())
        .toList();

List<CatalogChip> _chips(Object? o) => <CatalogChip>[
  for (final Map<String, dynamic> m in _maps(o))
    if (m['id'] is String && m['name'] is String)
      CatalogChip(m['id'] as String, m['name'] as String),
];

List<CatalogCategory> _parseCategories(Object? o) => <CatalogCategory>[
  for (final Map<String, dynamic> m in _maps(o))
    if (m['id'] is String && m['name'] is String)
      CatalogCategory(
        m['id'] as String,
        m['name'] as String,
        _chips(m['subcategories']),
      ),
];

class CatalogPage {
  const CatalogPage({
    required this.catalog,
    required this.newIds,
    required this.ids,
    this.minOrderUnits,
    this.minOrderAmount,
    this.categories = const <CatalogCategory>[],
    this.subcategories = const <CatalogChip>[],
  });

  /// Igual que la web: si hay categorías se navega en dos filas (categoría →
  /// sus subcategorías); si no, solo la fila plana de [subcategories].
  final List<CatalogCategory> categories;
  final List<CatalogChip> subcategories;

  /// Pedido mínimo que fijó el proveedor (null = sin regla).
  final int? minOrderUnits;
  final int? minOrderAmount;

  final VisitorCatalog catalog;
  final List<String> newIds;
  final List<String> ids;
}

final Provider<VisitorCatalogApi> visitorCatalogApiProvider =
    Provider<VisitorCatalogApi>(
      (Ref ref) => VisitorCatalogApi(
        ref.watch(dioProvider),
        isReseller: (String id) =>
            ref.read(sharedCatalogIdsProvider).contains(id),
      ),
    );

/// Catálogos que los proveedores le compartieron al revendedor, con la forma de
/// los de Comprar. `shortUuid` = id del catálogo (se abren por id, no por enlace).
final Provider<List<VisitorCatalog>> sharedBuyCatalogsProvider =
    Provider<List<VisitorCatalog>>((Ref ref) {
      if (!ref.watch(isSignedInProvider)) return const <VisitorCatalog>[];
      final List<Catalog> shared =
          ref.watch(sharedCatalogsControllerProvider).value?.catalogs ??
          const <Catalog>[];
      return <VisitorCatalog>[
        for (final Catalog c in shared)
          VisitorCatalog(
            shortUuid: c.id,
            catalogId: c.id,
            name: c.displayName,
            logoUrl: c.providerLogoUrl,
            providerName: c.providerName,
            bannerUrl: c.bannerUrl ?? c.ogImageUrl ?? c.providerBannerUrl,
            priceField: c.priceField,
          ),
      ];
    });

final Provider<Set<String>> sharedCatalogIdsProvider = Provider<Set<String>>(
  (Ref ref) => <String>{
    for (final VisitorCatalog c in ref.watch(sharedBuyCatalogsProvider))
      c.catalogId,
  },
);

/// Lo que muestra Comprar: los compartidos por proveedores y los que el usuario
/// guardó por enlace (sin repetir).
final Provider<List<VisitorCatalog>> buyCatalogsProvider =
    Provider<List<VisitorCatalog>>((Ref ref) {
      final List<VisitorCatalog> shared = ref.watch(sharedBuyCatalogsProvider);
      final Set<String> sharedIds = ref.watch(sharedCatalogIdsProvider);
      return <VisitorCatalog>[
        ...shared,
        ...ref
            .watch(visitorCatalogsProvider)
            .where((VisitorCatalog c) => !sharedIds.contains(c.shortUuid)),
      ];
    });

const String _cacheKey = 'visitor_catalogs';

/// Catálogos guardados por enlace, en el celular (más reciente primero).
class VisitorCatalogsController extends Notifier<List<VisitorCatalog>> {
  @override
  List<VisitorCatalog> build() {
    // Al iniciar sesión (o abrir la app con sesión) se funde con la cuenta.
    ref.listen<bool>(isSignedInProvider, (bool? _, bool signedIn) {
      if (signedIn) syncWithCloud();
    });
    if (ref.read(isSignedInProvider)) Future<void>.microtask(syncWithCloud);
    final String? raw = ref.read(localCacheProvider).get(_cacheKey);
    if (raw == null) return const <VisitorCatalog>[];
    try {
      final List<VisitorCatalog> saved = (jsonDecode(raw) as List<dynamic>)
          .map(
            (dynamic e) =>
                VisitorCatalog.fromJson((e as Map).cast<String, dynamic>()),
          )
          .toList();
      Future<void>.microtask(_fillMissing);
      return saved;
    } catch (_) {
      return const <VisitorCatalog>[];
    }
  }

  /// Catálogos guardados antes de que se guardara banner/proveedor: se
  /// completan en segundo plano (si falla la red, se reintenta al reabrir).
  Future<void> _fillMissing() async {
    for (final VisitorCatalog c in state.toList()) {
      if ((c.bannerUrl != null || c.providerName != null) && c.phone != null) {
        continue;
      }
      try {
        final CatalogPage p = await ref
            .read(visitorCatalogApiProvider)
            .fetchPage(c.shortUuid);
        await _save(<VisitorCatalog>[
          for (final VisitorCatalog x in state)
            x.shortUuid == c.shortUuid ? p.catalog : x,
        ]);
      } catch (_) {}
    }
  }

  Future<void> _save(List<VisitorCatalog> next) async {
    state = next;
    await ref
        .read(localCacheProvider)
        .put(
          _cacheKey,
          jsonEncode(next.map((VisitorCatalog c) => c.toJson()).toList()),
        );
  }

  Future<void> add(VisitorCatalog c) async {
    await _save(<VisitorCatalog>[
      c,
      ...state.where((VisitorCatalog x) => x.shortUuid != c.shortUuid),
    ]);
    unawaited(syncWithCloud());
  }

  Future<void> remove(String shortUuid) async {
    final String? catalogId = state
        .where((VisitorCatalog x) => x.shortUuid == shortUuid)
        .map((VisitorCatalog x) => x.catalogId)
        .firstOrNull;
    await _save(
      state.where((VisitorCatalog x) => x.shortUuid != shortUuid).toList(),
    );
    if (catalogId != null && ref.read(isSignedInProvider)) {
      try {
        await ref.read(visitorCatalogApiProvider).removeFromLibrary(catalogId);
      } catch (_) {} // best-effort: sin red, queda en la cuenta.
    }
  }

  /// Sube lo del celular a la cuenta y trae lo que solo estaba en la cuenta
  /// (guardado desde otro celular). Sin sesión o sin red no hace nada.
  Future<void> syncWithCloud() async {
    if (!ref.read(isSignedInProvider)) return;
    try {
      final VisitorCatalogApi api = ref.read(visitorCatalogApiProvider);
      final List<({String shortUuid, String catalogId})> remote = await api
          .syncLibrary(state);
      final Set<String> have = <String>{
        for (final VisitorCatalog c in state) c.catalogId,
      };
      final List<VisitorCatalog> fetched = <VisitorCatalog>[];
      for (final r in remote.where((r) => !have.contains(r.catalogId))) {
        try {
          fetched.add((await api.fetchPage(r.shortUuid)).catalog);
        } catch (_) {} // un catálogo caído no frena el resto.
      }
      if (fetched.isNotEmpty) {
        await _save(<VisitorCatalog>[...state, ...fetched]);
      }
    } catch (_) {}
  }
}

final NotifierProvider<VisitorCatalogsController, List<VisitorCatalog>>
visitorCatalogsProvider =
    NotifierProvider<VisitorCatalogsController, List<VisitorCatalog>>(
      VisitorCatalogsController.new,
    );

/// Pedido mínimo vigente del catálogo (se lee al abrir "Tu pedido" para no
/// usar una regla vieja guardada en el celular). Falla en silencio: el backend
/// igual rechaza el pedido y la app muestra su mensaje.
final visitorOrderRulesProvider = FutureProvider.autoDispose
    .family<({int? units, int? amount}), String>((Ref ref, String code) async {
      try {
        final CatalogPage p = await ref
            .watch(visitorCatalogApiProvider)
            .fetchPage(code);
        return (units: p.minOrderUnits, amount: p.minOrderAmount);
      } catch (_) {
        return (units: null, amount: null);
      }
    });

/// Consulta de la pantalla del catálogo: texto y un filtro opcional.
typedef VisitorCatalogQuery = ({
  String code,
  String search,
  bool byCategory,
  String? chipId,
});

/// Resultado de una consulta: catálogo, productos y filtros disponibles.
typedef VisitorCatalogResult = ({
  VisitorCatalog catalog,
  List<VisitorProduct> products,
  List<CatalogCategory> categories,
  List<CatalogChip> subcategories,

  /// Siguiente tanda de productos (scroll infinito); lista vacía = no quedan.
  /// `null` si no hay más allá de `products`.
  Future<List<VisitorProduct>> Function()? loadMore,
});

/// Tamaño de cada tanda de productos del catálogo del visitante.
const int kVisitorCatalogPageSize = 60;

/// Productos de un catálogo: nuevos primero y el resto, cada grupo en orden
/// aleatorio nuevo en cada apertura (autoDispose vuelve a ejecutarlo). Entrega
/// la primera tanda y `loadMore` para las siguientes (scroll infinito).
final visitorCatalogQueryProvider = FutureProvider.autoDispose
    .family<VisitorCatalogResult, VisitorCatalogQuery>((
      Ref ref,
      VisitorCatalogQuery q,
    ) async {
      final VisitorCatalogApi api = ref.watch(visitorCatalogApiProvider);
      final CatalogPage p = await api.fetchPage(
        q.code,
        search: q.search,
        categoryId: q.byCategory ? q.chipId : null,
        subcategoryId: q.byCategory ? null : q.chipId,
      );
      final Set<String> newIds = p.newIds.toSet();
      final List<String> ids = <String>{
        ...p.newIds.toList()..shuffle(),
        ...(p.ids.where((String i) => !newIds.contains(i)).toList()..shuffle()),
      }.toList();
      final bool shared = api.isSharedCode(q.code);
      final bool prices = (await ref.watch(
        catalogAccessProvider(p.catalog.catalogId).future,
      )).canSeePrices;
      Future<List<VisitorProduct>> fetch(List<String> batch) async =>
          <VisitorProduct>[
            for (final VisitorProduct x in await api.previews(
              batch,
              p.catalog.catalogId,
              shared: shared,
            ))
              if (prices)
                newIds.contains(x.id) ? x.asNew() : x
              else
                (newIds.contains(x.id) ? x.asNew() : x).withoutPrices(),
          ];
      final List<String> rest = ids.skip(kVisitorCatalogPageSize).toList();
      final List<VisitorProduct> first = await fetch(
        ids.take(kVisitorCatalogPageSize).toList(),
      );
      Future<List<VisitorProduct>> loadMore() async {
        while (rest.isNotEmpty) {
          final List<String> batch = rest
              .take(kVisitorCatalogPageSize)
              .toList();
          final List<VisitorProduct> next = await fetch(batch);
          rest.removeRange(0, batch.length); // solo si la red no falló
          if (next.isNotEmpty) return next;
        }
        return const <VisitorProduct>[];
      }

      return (
        catalog: p.catalog,
        products: first,
        categories: p.categories,
        subcategories: p.subcategories,
        loadMore: rest.isEmpty ? null : loadMore,
      );
    });

/// Igual que [visitorCatalogQueryProvider] sin filtros (chat y otros usos).
final visitorCatalogProductsProvider = FutureProvider.autoDispose
    .family<(VisitorCatalog, List<VisitorProduct>), String>((
      Ref ref,
      String code,
    ) async {
      final VisitorCatalogResult r = await ref.watch(
        visitorCatalogQueryProvider((
          code: code,
          search: '',
          byCategory: false,
          chipId: null,
        )).future,
      );
      return (r.catalog, r.products);
    });

/// Novedades: los 6 productos nuevos más recientes de cada catálogo guardado.
final FutureProvider<List<(VisitorCatalog, VisitorProduct)>>
visitorFeedProvider =
    FutureProvider.autoDispose<List<(VisitorCatalog, VisitorProduct)>>((
      Ref ref,
    ) async {
      final VisitorCatalogApi api = ref.watch(visitorCatalogApiProvider);
      final List<VisitorCatalog> saved = ref.watch(buyCatalogsProvider);
      final List<List<(VisitorCatalog, VisitorProduct)>> per =
          await Future.wait(
            saved.map((VisitorCatalog c) async {
              try {
                final CatalogPage p = await api.fetchPage(c.shortUuid);
                final List<VisitorProduct> prods = await api.previews(
                  p.newIds.take(6).toList(),
                  p.catalog.catalogId,
                  shared: api.isSharedCode(c.shortUuid),
                );
                final bool prices = (await ref.watch(
                  catalogAccessProvider(p.catalog.catalogId).future,
                )).canSeePrices;
                return <(VisitorCatalog, VisitorProduct)>[
                  for (final VisitorProduct x in prods)
                    (p.catalog, prices ? x : x.withoutPrices()),
                ];
              } catch (_) {
                return <
                  (VisitorCatalog, VisitorProduct)
                >[]; // un catálogo caído no tumba el feed
              }
            }),
          );
      return per
          .expand((List<(VisitorCatalog, VisitorProduct)> l) => l)
          .toList();
    });

const String _seenKey = 'visitor_seen';

/// Ids de productos nuevos ya vistos en las "historias" (en el celular).
/// shortcut: guarda los últimos 500; suficiente mientras el feed trae 6 por catálogo.
class VisitorSeenController extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    final String? raw = ref.read(localCacheProvider).get(_seenKey);
    if (raw == null) return <String>{};
    try {
      return (jsonDecode(raw) as List<dynamic>).cast<String>().toSet();
    } catch (_) {
      return <String>{};
    }
  }

  Future<void> mark(String id) async {
    if (state.contains(id)) return;
    final Set<String> next = <String>{...state, id};
    state = next;
    final List<String> l = next.toList();
    await ref
        .read(localCacheProvider)
        .put(_seenKey, jsonEncode(l.sublist(max(0, l.length - 500))));
  }
}

final NotifierProvider<VisitorSeenController, Set<String>> visitorSeenProvider =
    NotifierProvider<VisitorSeenController, Set<String>>(
      VisitorSeenController.new,
    );
