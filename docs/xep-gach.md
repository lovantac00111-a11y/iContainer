# Xếp Gạch trong iContainer

Công cụ iOS tích hợp vào tiến trình game qua TweakLoader, dùng bàn 9×9 với luật xóa hàng, cột và khối 3×3 của dự án Android `XepGach`. Không dùng cho game có luật khác hoặc bàn 8×8.

Màn hình game dùng tỉ lệ dọc **9:20**. Ảnh nhận diện được cắt về vùng 9:20 ở giữa; tọa độ kéo được quy đổi vào vùng 9:20 tương ứng trong cửa sổ game, loại phần viền dư. Giả định game được đặt giữa ảnh/cửa sổ; nếu ảnh ghi hình bao gồm cả giao diện host hoặc game nằm lệch trong ảnh, cần mở game toàn màn hình trước khi căn vùng. Cấu hình trước khi có quy đổi 9:20 phải căn lại một lần.

## Mở công cụ

- Trong đa nhiệm, bấm biểu tượng lưới trên thanh cửa sổ game.
- Với game toàn màn hình, bật **Mở công cụ Xếp Gạch khi chạy game** trong cài đặt của game, rồi mở lại game.
- Game cần cho phép nạp TweakLoader. Mỗi nút cửa sổ gửi thông báo đến đúng PID của game.

## Thiết lập và chạy

1. Mở ván chơi và bấm **Lấy ảnh game**. Cho phép ghi màn hình nếu iOS hỏi. Công cụ xử lý khung hình trong bộ nhớ, không ghi video ra file, không gửi ảnh lên mạng và không bật microphone.
2. Bấm **Căn vùng**. Trên ảnh tĩnh, chọn lần lượt hai góc bàn, hai góc vùng của từng khay trong ba khay, rồi tâm hai ô gạch nằm cạnh nhau theo chiều ngang trong khay để xác định cỡ ô. Các vùng khay cần bao trọn mọi vị trí của hình gạch, không bao gồm nút hoặc chữ màu. Nếu không có hai ô liền nhau, căn khi lượt tiếp theo có hình phù hợp.
3. Bấm **Quét / Xem**: ô có gạch viền đỏ, ô trống viền xanh, ba khay hiển thị hình đã nhận. Nếu ảnh hoặc hình nhận sai, căn lại trước khi chạy.
4. Bấm **Chạy**. Auto Click tạm dừng và ẩn trong lúc công cụ Xếp Gạch đang mở để tránh xung đột và che ảnh. Công cụ kiểm tra hai ảnh liên tiếp trước khi giải, kiểm tra nguồn trước mỗi lần kéo và đối chiếu bàn sau khi thả. Sai lệch làm dừng chuỗi; không tự kéo tiếp dựa trên bàn sai.
5. Nếu gạch được kéo lên nhưng thả lệch, chỉnh **Độ lệch kéo** (số ô ngón tay nằm dưới ô gạch được giữ), quét lại rồi chạy. Giá trị ban đầu là 1 ô; tùy game có thể cần 0 hoặc giá trị khác.

**Thu gọn** giữ lại nút mở bảng. **Dừng** hủy chuỗi kéo; **Đóng** dừng công cụ và phiên lấy ảnh do công cụ mở. Xuống nền hoặc đổi kích thước cửa sổ trong khi chạy sẽ dừng thao tác. Khi đổi tỉ lệ hoặc xoay màn hình, cần kiểm tra/căn lại vùng.

Cấu hình vùng và độ lệch lưu tại `Library/Application Support/iContainer/XepGach.plist` trong vùng dữ liệu của game/container. Không tự mở ghi hình hoặc tự chạy khi khởi động.

## Phạm vi bản chuyển sang iOS

- Bộ giải C có giới hạn số nút tìm kiếm, xét thứ tự ba mảnh, kiểm tra va chạm và xóa đồng thời hàng/cột/khối; hàm chấm điểm được điều chỉnh cho bản native, không phải bản sao đầy đủ của mọi tối ưu Kotlin.
- Giữ các ngưỡng RGB và quy tắc 9 mẫu/ô từ `ScannerPixelPolicy` và `BoardSamplingPolicy`; khay dùng vùng và cỡ ô đã căn, không thay thế toàn bộ bộ tự phát hiện hình/vùng của Android.
- Chưa chuyển hệ học offset, Room/WorkManager và đồng bộ Supabase. Không mang khóa hoặc cấu hình Supabase của dự án Android vào iContainer.
- ReplayKit và thao tác chạm tổng hợp phải kiểm tra trên iPhone thực tế, đặc biệt với Unity/Metal và cửa sổ đa nhiệm. Kiểm tra ảnh xem trước để bảo đảm vùng game nằm đúng giữa khung 9:20 trước khi căn vùng và chạy.
- Công cụ không thêm quyền thao tác trên PiP hoặc ứng dụng bên ngoài iContainer.

## Kiểm tra engine

Biên dịch `TweakLoader/XepGachEngine.c` cùng `tests/XepGachEngineTests.c`, rồi chạy executable. Bộ kiểm tra bao gồm xóa đồng thời, va chạm, chuẩn hóa hình, phát lại kế hoạch với mô hình luật độc lập, giới hạn tìm kiếm và nhận diện ảnh tổng hợp ở ba độ phân giải.

```sh
cc -std=c11 -O2 TweakLoader/XepGachEngine.c tests/XepGachEngineTests.c -lm -o /tmp/xepgach-tests
/tmp/xepgach-tests
```

## Công cụ Giải bài TriPeaks

Giải bài dùng chung bảng nổi, phiên lấy ảnh và cơ chế dừng của Xếp Gạch, với cấu hình riêng `TriPeaks.plist` trong dữ liệu container. Chỉ một trong hai công cụ được mở và chỉ một công cụ được bật khởi động cùng game.

- Trong đa nhiệm, bấm biểu tượng **♠** trên thanh cửa sổ game; ở toàn màn hình, bật **Mở công cụ Giải bài TriPeaks khi chạy game** trong cài đặt game rồi mở lại.
- Bấm **Lấy ảnh game**, sau đó **Căn vùng**. Chọn 7 điểm: hai góc vùng bàn bài, hai góc lá mục tiêu ở dưới bên phải, tâm lá úp trên cùng của chồng rút, hai góc của một lá mở hoàn chỉnh trên bàn. Vùng bàn không bao gồm mục tiêu, bài rút hoặc nút mua thêm. Độ lớn lá mẫu được dùng để phân biệt chữ góc với chữ lớn giữa lá.
- Bấm **Quét / Xem**. Kiểm tra giá trị mục tiêu, các lá được khoanh và tên lá hiển thị. Xanh là nối được với mục tiêu, cam là lá mở chưa nối được. Nhận diện sai/thiếu thì căn lại trước khi Chạy.
- Bấm **Chạy**. Luật là A–2–…–Q–K–A, cả hai chiều, không xét chất. Bộ giải tìm chuỗi dài nhất trong các lá đã đọc, chỉ bấm một lá rồi quét lại; không đoán giá trị các lá đang úp. Không có bảo đảm thắng khi thông tin bài chưa đầy đủ hoặc giới hạn tìm kiếm đã đạt.
- **Tự rút** mặc định tắt. Khi bật, công cụ chỉ rút lúc không còn nước nối trong các lá nhận diện được và thấy lưng bài tím tại điểm đã căn, nằm dưới bàn bên trái mục tiêu. Không tự bấm nút +2, đổi mục tiêu thành vạn năng, mua lượt hoặc đóng thông báo. Nếu rút ra cùng hạng bài làm không xác minh được thay đổi, công cụ sẽ dừng để kiểm tra.
- Sau mỗi lần bấm phải đọc được mục tiêu mới đúng dự kiến. Nhận diện không rõ, bài chồng nhau, thay đổi bàn, xuống nền hoặc đổi kích thước đều dừng chuỗi. Nếu xuất hiện thắng/thua, công cụ dừng khi không còn đọc được trạng thái; người dùng tự xử lý màn kết quả.

Nhận diện dùng Apple Vision trên ảnh game dọc 9:20, dựa vào góc hạng bài và nền mặt bài sáng. Chưa hỗ trợ mọi bộ hình bài, lá vạn năng đã kích hoạt hay mọi bố cục. Bộ kiểm tra `TriPeaksEngineTests.c` đối chiếu 500 bàn nhỏ với tìm kiếm độc lập. `TriPeaksVisionTests.m` dùng ảnh màn 1 được cung cấp làm kiểm tra OCR trên macOS; cần chạy Actions/macOS để xác nhận vì Windows không có Apple Vision. Kết quả chạy thực tế trong game vẫn cần thử trên iPhone.
